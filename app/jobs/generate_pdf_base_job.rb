class GeneratePdfBaseJob < ApplicationJob
  DUPLEX_MODES = %w[none long_edge short_edge].freeze

  # Shared entry point for every PDF job. Subclasses don't override this; they
  # implement two hooks:
  #   parse_params   - read the params specific to this job type (and validate)
  #   generate_pdf_bin - build the PDF, returning a Tempfile
  # The find/parse/generate/store flow plus cancel/failure handling lives here
  # so it stays consistent across all job types.
  def perform(pdf_job_id, pdf_params)
    # PdfJobGate caps concurrent jobs and trims memory afterwards. The PdfJob is
    # loaded only once a slot is free so a job that waited in line doesn't hold
    # a stale snapshot (see report_progress).
    PdfJobGate.run do
      @pdf_job = PdfJob.find(pdf_job_id)
      @pdf_params = pdf_params
      begin
        parse_common_params
        parse_params
        store_pdf(generate_pdf_bin)
      rescue PdfGenerationCancelled
        @pdf_job.update!(status: "cancelled")
      rescue => e
        @pdf_job.update!(status: "failed", error_message: e.message)
        raise
      end
    end
  end

  # Print options shared by every job type (see the _print_options partial).
  def parse_common_params
    @print_backs = param_flag(@pdf_params["print_backs"])
    @duplex_mode = DUPLEX_MODES.include?(@pdf_params["duplex_mode"]) ? @pdf_params["duplex_mode"] : "none"
    @gap         = resolve_gap(@pdf_params["card_spacing"])
    @bleed       = resolve_bleed(@pdf_params["card_spacing"])
    @cut_marks   = param_flag(@pdf_params["cut_marks"])
  end

  # Hook: subclasses read their own params (deck_id / card_ids / scenario) here.
  def parse_params
    raise NotImplementedError, "#{self.class} must implement #{__method__}"
  end

  def generate_pdf_bin
    cards_hash = get_cards_hash
    @pdf_job.update!(max_progress: cards_hash.values.sum)
    Rails.logger.info("Starting PDF job=#{@pdf_job.short_id} type=#{self.class.name} cards=#{@pdf_job.max_progress} duplex=false")
    pdf_tmp = PdfHelper.generate(cards_hash, "LETTER", job_id: @pdf_job.id) do |idx|
      report_progress(idx)
    end
    pdf_tmp
  end

  # Cooperative cancellation: the "Cancel" button (see pdf_jobs_controller's
  # cancel action) just flips the job's stored status, so the running job has
  # to notice it itself - checked on every drawn image, same cadence as the
  # progress update it rides along with. Checked BEFORE updating progress:
  # `@pdf_job` is a stale in-memory snapshot (its `status` is whatever it was
  # when the job started), and `update!`/`save!` writes the whole record, so
  # updating first would overwrite a fresh "cancelled" back to "pending".
  def report_progress(idx)
    raise PdfGenerationCancelled if PdfJob.find(@pdf_job.id).status == "cancelled"
    @pdf_job.update!(current_progress: idx)
    # Log one progress line per page (every 9 cards) to keep logs readable
    if idx % PdfHelper::CARDS_PER_PAGE == 0 || idx == @pdf_job.max_progress
      Rails.logger.info("Progress job=#{@pdf_job.short_id} #{idx}/#{@pdf_job.max_progress} cards (#{(idx.to_f / @pdf_job.max_progress * 100).round}%)")
    end
  end

  # Builds the [{ front_url:, back_url:, quantity: }] records array for a duplex
  # job. Warms the card metadata cache concurrently first, driving the progress
  # bar during the fetch phase so the UI isn't stuck "initializing" while all
  # the ArkhamDB lookups happen. Progress during warm-up is scaled against the
  # final total_images so the bar advances smoothly into the drawing phase.
  #
  # cards_hash is { front_image_url => quantity }.
  def build_records_with_backs(cards_hash, total_images)
    card_ids = cards_hash.keys.map { |url| File.basename(url, ".*") }

    # Reserve the first ~10% of the progress bar for the metadata warm-up so
    # the user sees immediate movement, then drawing fills the remaining 90%.
    warmup_span = [ (total_images * 0.1).ceil, 1 ].max
    @pdf_job.update!(max_progress: total_images, current_progress: 0)

    ArkhamDbHelper.warm_card_meta_cache(card_ids) do |done, total|
      scaled = (done.to_f / total * warmup_span).floor
      @pdf_job.update!(current_progress: scaled)
    end

    cards_hash.map do |front_url, quantity|
      card_id  = File.basename(front_url, ".*")
      back_url = ArkhamDbHelper.resolve_back_url(card_id)
      Rails.logger.debug("Card #{card_id} back_url=#{back_url}")
      { front_url: front_url, back_url: back_url, quantity: quantity }
    end
  end

  # For front-only printing (card backs OFF): turns [{ front_url:, back_url:,
  # quantity: }] records into the { image_url => quantity } hash
  # PdfHelper.generate takes, adding every REAL back (investigator reverse,
  # double-sided acts/agendas, linked locations/enemies, ...) as its own card
  # directly after its front, so content on a card's reverse is never lost.
  # Generic card backs are local asset paths (CardBackHelper), not http URLs,
  # and are skipped. Each copy of a card needs its own back, so a back's count
  # is its front's quantity (summed when several fronts share one back).
  def fronts_with_real_backs(records)
    records.each_with_object({}) do |r, out|
      out[r[:front_url]] = (out[r[:front_url]] || 0) + r[:quantity]
      out[r[:back_url]] = (out[r[:back_url]] || 0) + r[:quantity] if real_back?(r[:back_url])
    end
  end

  def real_back?(url)
    url.to_s.start_with?("http")
  end

  # Persists the finished PDF via PdfStorage (S3 in production, local disk in
  # dev without AWS) and marks the job completed. Returns the stored file_url.
  def store_pdf(pdf_tmp)
    file_url = PdfStorage.store(@pdf_job.id, pdf_tmp.path)

    Rails.logger.info("Stored job=#{@pdf_job.short_id} mode=#{PdfStorage.mode} file_url=#{file_url}")
    @pdf_job.update!(
      status: "completed",
      file_url: file_url,
      current_progress: @pdf_job.max_progress,
      warnings: missing_image_warnings
    )
    file_url
  ensure
    pdf_tmp&.close!
  end

  # Cards whose image could not be loaded are left blank in the PDF (see
  # PdfHelper.missing_images). Turns them into user-facing warnings, one per
  # card, and logs a single summary line.
  def missing_image_warnings
    missing = PdfHelper.take_missing_images
    return [] if missing.empty?

    warnings = missing.group_by { |source, _| File.basename(source.to_s, ".*") }.map do |card, entries|
      { "card" => card, "copies" => entries.sum { |_, info| info[:count] }, "reason" => entries.first.last[:reason] }
    end
    summary = warnings.map { |w| "#{w['card']} x#{w['copies']} (#{w['reason']})" }.join("; ")
    Rails.logger.warn("PDF job=#{@pdf_job.short_id} completed with #{warnings.size} card(s) missing from the PDF: #{summary}")
    warnings
  end

  def get_cards_hash
    raise NotImplementedError, "#{self.class} must implement #{__method__}"
  end

  private

  # Coerces a checkbox-style param to a boolean. The frontend sends a real JSON
  # boolean, but depending on parameter parsing it can arrive as the boolean
  # `false` OR the string "false"/"0" — so a bare `param != false` check is
  # unreliable. Treats false, "false", "0", "" and nil as false; everything
  # else (including true and "true") as true. `default` is used when the param
  # is absent entirely.
  def param_flag(value, default: true)
    return default if value.nil?

    !%w[false 0].include?(value.to_s.strip.downcase) && value != false
  end

  # Maps the "card_spacing" param (from the shared _print_options partial)
  # to a gap size. `false` is kept for older cached JS that still sends a
  # boolean rather than "none"/"home"/"printshop".
  def resolve_gap(card_spacing)
    case card_spacing
    when false, "none" then PdfHelper::NO_GAP
    when "printshop" then PdfHelper::PRINTSHOP_GAP
    else PdfHelper::HOME_GAP
    end
  end

  # "printshop" pairs PRINTSHOP_GAP with a matching bleed, so the two
  # neighboring cards' bleed exactly fills the gap instead of leaving it
  # blank (see PdfHelper::BLEED). Other spacing modes get no bleed.
  def resolve_bleed(card_spacing)
    card_spacing == "printshop" ? PdfHelper::BLEED : PdfHelper::NO_GAP
  end
end
