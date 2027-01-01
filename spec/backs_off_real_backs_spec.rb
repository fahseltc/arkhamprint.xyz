require "rails_helper"

# With "Print card backs" OFF, any card whose reverse is real content (not a
# generic card back) prints that reverse as its own card, right after its
# front. See GeneratePdfBaseJob#fronts_with_real_backs.
RSpec.describe "Card backs OFF prints real backs as their own cards" do
  let(:fake_pdf) { instance_double(Tempfile, path: "/tmp/fake.pdf", close!: nil) }
  let(:generic_back) { Rails.root.join("app/assets/images/card_backs/mythos.jpg").to_s }

  before do
    allow(PdfStorage).to receive(:store).and_return("local:test.pdf")
    allow(ArkhamDbHelper).to receive(:warm_card_meta_cache)
  end

  def run(job_class, params)
    pdf_job = PdfJob.create!(status: "pending")
    job_class.new.perform(pdf_job.id, params)
    PdfJob.find(pdf_job.id)
  end

  describe "#fronts_with_real_backs" do
    subject(:job) { GeneratePdfFromScenarioJob.new }

    it "places each real back right after its front, skipping generic backs" do
      out = job.fronts_with_real_backs([
        { front_url: "https://x/05055.png", back_url: "https://x/05055b.png", quantity: 1 },
        { front_url: "https://x/05060.png", back_url: generic_back, quantity: 2 },
        { front_url: "https://x/05044.png", back_url: "https://x/05044b.png", quantity: 1 }
      ])
      expect(out.to_a).to eq([
        [ "https://x/05055.png", 1 ], [ "https://x/05055b.png", 1 ],
        [ "https://x/05060.png", 2 ],
        [ "https://x/05044.png", 1 ], [ "https://x/05044b.png", 1 ]
      ])
    end

    it "prints one back per copy, summing fronts that share a back" do
      out = job.fronts_with_real_backs([
        { front_url: "https://x/82018.png", back_url: "https://x/82017b.png", quantity: 1 },
        { front_url: "https://x/82019.png", back_url: "https://x/82017b.png", quantity: 2 }
      ])
      expect(out["https://x/82017b.png"]).to eq(3)
    end
  end

  it "scenario job includes linked and double-sided backs" do
    allow(ArkhamDbHelper).to receive(:scenarios_index).and_return("campaigns" => [ { "file" => "02_x.json" } ])
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:read).with(ArkhamDbHelper::CAMPAIGNS_DIR.join("02_x.json")).and_return({ "missions" => { "S" => { "scenario_cards" => [
      { "id" => "05055", "has_back" => true, "back_id" => "05055b", "faction_code" => "mythos", "quantity" => 1 },
      { "id" => "05060", "has_back" => false, "faction_code" => "mythos", "quantity" => 2 }
    ] } } }.to_json)

    expect(PdfHelper).to receive(:generate) do |cards, *|
      expect(cards.keys).to eq(%w[05055 05055b 05060].map { |id| "https://arkhamdb.com/bundles/cards/#{id}.png" })
      fake_pdf
    end
    job = run(GeneratePdfFromScenarioJob, "scenario_title" => "S", "campaign_file" => "02_x.json", "print_backs" => false)
    expect(job.max_progress).to eq(4)
  end

  it "deck job includes the investigator back and other double-sided cards" do
    allow(ArkhamDbHelper).to receive(:fetch_deck).and_return(cards: { "01001" => 1, "01025" => 2, "06021" => 1 }, investigator_code: "01001")
    allow(ArkhamDbHelper).to receive(:bonded_cards_for).and_return({})
    allow(ArkhamDbHelper).to receive(:resolve_back_url) do |id|
      %w[01001 06021].include?(id) ? "https://arkhamdb.com/bundles/cards/#{id}b.png" : generic_back
    end

    expect(PdfHelper).to receive(:generate) do |cards, *|
      expect(cards.keys).to eq(%w[01001 01001b 01025 06021 06021b].map { |id| "https://arkhamdb.com/bundles/cards/#{id}.png" })
      fake_pdf
    end
    run(GeneratePdfFromDeckJob, "deck_id" => "1", "print_backs" => false)
  end

  it "card list job includes double-sided backs" do
    allow(ArkhamDbHelper).to receive(:resolve_back_url) do |id|
      id == "01001" ? "https://arkhamdb.com/bundles/cards/01001b.png" : generic_back
    end
    expect(PdfHelper).to receive(:generate) do |cards, *|
      expect(cards).to eq(
        "https://arkhamdb.com/bundles/cards/01001.png" => 1,
        "https://arkhamdb.com/bundles/cards/01001b.png" => 1,
        "https://arkhamdb.com/bundles/cards/01025.png" => 1
      )
      fake_pdf
    end
    run(GeneratePdfFromCardListJob, "card_ids" => %w[01001 01025], "print_backs" => false)
  end
end
