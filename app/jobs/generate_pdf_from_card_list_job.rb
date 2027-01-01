class GeneratePdfFromCardListJob < GeneratePdfBaseJob
  # An ArkhamDB card code: 5 digits plus an optional letter suffix
  # (01024, 03322a, 03322ab).
  CARD_CODE = /\A\d{5}[a-z]{0,2}\z/
  # A link to a single card's page, e.g. https://arkhamdb.com/card/01024
  # (also es./fr./de. etc.); the code is pulled out of it.
  CARD_URL = %r{\Ahttps?://(?:[a-z]{2}\.)?arkhamdb\.com/card/(\d{5}[a-z]{0,2})\b}i

  def parse_params
    entries = Array(@pdf_params["card_ids"]).map { |e| e.to_s.strip }.reject(&:empty?)
    raise ArgumentError, "card_ids must be present" if entries.empty?

    @card_ids, invalid = normalize_card_ids(entries)
    return if invalid.empty?

    # Fail before any image downloads, with a message the user can act on
    # (it's shown in the "Failed:" dialog). Users have pasted collector
    # numbers (184, 185, ...) and set/cycle page links, which can't work here.
    shown = invalid.first(8).map { |e| e.length > 40 ? "#{e[0, 40]}..." : e }
    more  = invalid.size > shown.size ? " (and #{invalid.size - shown.size} more)" : ""
    raise ArgumentError,
          "These aren't ArkhamDB card IDs: #{shown.join(', ')}#{more}. " \
          "Use 5-digit card IDs like 01024, or card links like https://arkhamdb.com/card/01024. " \
          "Whole sets and cycles can't be printed from this tab."
  end

  # Returns [codes, invalid_entries]. Card links become their code; codes are
  # lowercased.
  def normalize_card_ids(entries)
    codes, invalid = [], []
    entries.each do |entry|
      code = entry[CARD_URL, 1] || entry
      code = code.downcase
      code.match?(CARD_CODE) ? codes << code : invalid << entry
    end
    [ codes, invalid ]
  end

  def generate_pdf_bin
    # cards_hash is { front_image_url => quantity }
    cards_hash = get_cards_hash
    images_per_card = @print_backs ? 2 : 1
    total_images = cards_hash.values.sum * images_per_card
    Rails.logger.info("Starting PDF job=#{@pdf_job.short_id} type=#{self.class.name} cards=#{cards_hash.values.sum} duplex=#{@print_backs} duplex_mode=#{@duplex_mode}")

    if @print_backs
      records = build_records_with_backs(cards_hash, total_images)
      PdfHelper.generate_with_backs(records, "LETTER", duplex_mode: @duplex_mode, gap: @gap, bleed: @bleed, cut_marks: @cut_marks, job_id: @pdf_job.id) do |idx|
        report_progress(idx)
      end
    else
      # Backs off: double-sided cards still print their reverse, as its own
      # card right after the front (see fronts_with_real_backs).
      records = build_records_with_backs(cards_hash, cards_hash.values.sum)
      cards_hash = fronts_with_real_backs(records)
      @pdf_job.update!(max_progress: cards_hash.values.sum, current_progress: 0)
      PdfHelper.generate(cards_hash, "LETTER", gap: @gap, bleed: @bleed, cut_marks: @cut_marks, job_id: @pdf_job.id) do |idx|
        report_progress(idx)
      end
    end
  end

  def get_cards_hash
    cards_hash = {}
    @card_ids.each do |id|
      canonical = ArkhamDbHelper.canonical_card_code(id)
      if canonical != id
        Rails.logger.info("Card list: #{id} is a two-sided card stored as #{canonical}/#{id}b on ArkhamDB; using #{canonical}")
        id = canonical
      end
      img_url = ArkhamDbHelper.get_card_image_url(id)
      cards_hash[img_url] = (cards_hash[img_url] || 0) + 1 if img_url.present?
    end
    Rails.logger.info(cards_hash)
    cards_hash
  end
end
