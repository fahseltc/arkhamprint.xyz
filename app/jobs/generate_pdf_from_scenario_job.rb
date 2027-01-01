class GeneratePdfFromScenarioJob < GeneratePdfBaseJob
  def parse_params
    scenario_title = @pdf_params.fetch("scenario_title")
    campaign_file  = @pdf_params.fetch("campaign_file")

    index = ArkhamDbHelper.scenarios_index
    campaign = index.fetch("campaigns", []).find { |entry| entry["file"] == campaign_file }
    raise "Campaign not found" unless campaign

    scenario_json = JSON.parse(File.read(ArkhamDbHelper::CAMPAIGNS_DIR.join(campaign_file)))
    missions = scenario_json.fetch("missions", {})

    scenario = missions[scenario_title]
    raise "Scenario not found" if scenario.nil?
    @scenario_cards = scenario["scenario_cards"]

    raise "Scenario has no cards" if @scenario_cards.empty?
  end

  def generate_pdf_bin
    records = get_scenario_card_records
    images_per_card = @print_backs ? 2 : 1
    @pdf_job.update!(max_progress: records.sum { |r| r[:quantity] } * images_per_card)
    Rails.logger.info("Starting PDF job=#{@pdf_job.short_id} type=#{self.class.name} cards=#{records.sum { |r| r[:quantity] }} duplex=#{@print_backs} duplex_mode=#{@duplex_mode}")

    if @print_backs
      PdfHelper.generate_with_backs(records, "LETTER", duplex_mode: @duplex_mode, gap: @gap, bleed: @bleed, cut_marks: @cut_marks, job_id: @pdf_job.id) do |idx|
        report_progress(idx)
      end
    else
      # Backs off: real backs (acts/agendas, linked locations, ...) still
      # print, as their own cards right after their fronts.
      front_counts = fronts_with_real_backs(records)
      @pdf_job.update!(max_progress: front_counts.values.sum)
      PdfHelper.generate(front_counts, "LETTER", gap: @gap, bleed: @bleed, cut_marks: @cut_marks, job_id: @pdf_job.id) do |idx|
        report_progress(idx)
      end
    end
  end

  def get_scenario_card_records
    @scenario_cards.map do |card_info|
      # normalizing the id for use with the back side
      original_id = card_info["id"]
      base_id = original_id.end_with?("a") ? original_id.delete_suffix("a") : original_id

      front_url = ArkhamDbHelper.get_card_image_url(original_id)
      back_url = if card_info["has_back"]
        # back_id is set for "linked" cards, whose reverse is a separate
        # ArkhamDB card that doesn't follow the <id>b naming (e.g. 05085b's
        # back is 05085, and 82018-82021 all share 82017b). See arkham_import.
        ArkhamDbHelper.get_card_image_url(card_info["back_id"].presence || "#{base_id}b")
      else
        CardBackHelper.path_for(card_info["faction_code"])
      end

      { front_url: front_url, back_url: back_url, quantity: card_info["quantity"] }
    end
  end
end
