require "rails_helper"

# GeneratePdfFromScenarioJob#get_scenario_card_records picks each card's back
# image. "Linked" cards carry an explicit back_id (see arkham_import.rake)
# because their reverse is a separate card that doesn't follow <id>b naming.
RSpec.describe GeneratePdfFromScenarioJob do
  def records_for(cards)
    job = described_class.new
    job.instance_variable_set(:@scenario_cards, cards)
    job.get_scenario_card_records
  end

  def card(attrs)
    { "type_code" => "act", "faction_code" => "mythos", "quantity" => 1 }.merge(attrs)
  end

  it "uses back_id for a linked card" do
    rec = records_for([ card("id" => "05055", "has_back" => true, "back_id" => "05055b") ]).first
    expect(rec[:back_url]).to eq("https://arkhamdb.com/bundles/cards/05055b.png")
  end

  it "handles linked backs that don't follow <id>b naming" do
    backs = records_for([
      card("id" => "05085b", "has_back" => true, "back_id" => "05085"),
      card("id" => "82019", "has_back" => true, "back_id" => "82017b")
    ]).map { |r| r[:back_url] }
    expect(backs).to eq([ "https://arkhamdb.com/bundles/cards/05085.png", "https://arkhamdb.com/bundles/cards/82017b.png" ])
  end

  it "falls back to <id>b, stripping a trailing 'a', when there is no back_id" do
    backs = records_for([
      card("id" => "05044", "has_back" => true),
      card("id" => "04117a", "has_back" => true)
    ]).map { |r| r[:back_url] }
    expect(backs).to eq([ "https://arkhamdb.com/bundles/cards/05044b.png", "https://arkhamdb.com/bundles/cards/04117b.png" ])
  end

  it "uses the faction card back for single-sided cards" do
    rec = records_for([ card("id" => "05060", "has_back" => false, "type_code" => "treachery") ]).first
    expect(rec[:back_url]).to eq(CardBackHelper.path_for("mythos"))
  end

  it "marks every linked card in the bundled campaign data with its back_id" do
    linked = Dir[ArkhamDbHelper::CAMPAIGNS_DIR.join("[0-9][0-9]_*.json")].flat_map do |path|
      JSON.parse(File.read(path)).fetch("missions").values.flat_map { |m| m["scenario_cards"] }
    end.select { |c| c["back_id"] }
    expect(linked.size).to be >= 200
    expect(linked).to all(include("has_back" => true))
  end
end
