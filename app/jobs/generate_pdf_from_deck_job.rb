class GeneratePdfFromDeckJob < GeneratePdfBaseJob
  def parse_params
    @deck_id = @pdf_params["deck_id"]
    raise ArgumentError, "deck_id must be present" unless @deck_id.present?

    # "decklist" (published) or "deck" (unpublished-but-public). Defaults to
    # "decklist" so existing callers/links keep working. See issue #153.
    @deck_type = @pdf_params["deck_type"].presence || "decklist"
  end

  def generate_pdf_bin
    # cards_hash is { front_image_url => quantity }
    cards_hash = get_cards_hash

    if @print_backs
      total_images = cards_hash.values.sum * 2
      Rails.logger.info("Starting PDF job=#{@pdf_job.short_id} type=#{self.class.name} cards=#{cards_hash.values.sum} duplex=true duplex_mode=#{@duplex_mode}")
      records = build_records_with_backs(cards_hash, total_images)
      PdfHelper.generate_with_backs(records, "LETTER", duplex_mode: @duplex_mode, gap: @gap, bleed: @bleed, cut_marks: @cut_marks, job_id: @pdf_job.id) do |idx|
        report_progress(idx)
      end
    else
      # Front-only print. Any card whose reverse is real content (the
      # investigator's stats/setup side, double-sided story assets, ...) still
      # prints that reverse as its own card right after the front; generic
      # player card backs are skipped. See fronts_with_real_backs.
      records = build_records_with_backs(cards_hash, cards_hash.values.sum)
      cards_hash = fronts_with_real_backs(records)
      total_images = cards_hash.values.sum
      Rails.logger.info("Starting PDF job=#{@pdf_job.short_id} type=#{self.class.name} cards=#{total_images} duplex=false")
      @pdf_job.update!(max_progress: total_images, current_progress: 0)
      PdfHelper.generate(cards_hash, "LETTER", gap: @gap, bleed: @bleed, cut_marks: @cut_marks, job_id: @pdf_job.id) do |idx|
        report_progress(idx)
      end
    end
  end

  def get_cards_hash
    deck = ArkhamDbHelper.fetch_deck(@deck_id, @deck_type)
    @investigator_code = deck[:investigator_code]

    # deck_cards is { card_id => quantity }. Add any bonded cards (set aside by
    # the Dream-Eaters mechanic) whose parent is present in the deck — ArkhamDB's
    # deck API never lists these. Uses the static config/bonded_cards.json index.
    deck_cards = deck[:cards].dup
    ArkhamDbHelper.bonded_cards_for(deck_cards.keys).each do |bonded_id, qty|
      deck_cards[bonded_id] = (deck_cards[bonded_id] || 0) + qty
    end

    cards = deck_cards.transform_keys { |card_id| ArkhamDbHelper.get_card_image_url(card_id) }
    Rails.logger.info(cards)
    cards
  end
end
