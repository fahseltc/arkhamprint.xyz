require "rails_helper"

# CARD_IMAGE_SOURCE switches card art between ArkhamDB PNGs and the
# cdn.arkham.build webp images (see config/application.rb).
RSpec.describe "Card image source" do
  context "with :arkham_build" do
    before { Rails.application.config.card_image_source = :arkham_build }

    it "builds cdn.arkham.build webp URLs" do
      expect(ArkhamDbHelper.get_card_image_url("03020")).to eq("https://cdn.arkham.build/optimized/03020.webp")
    end

    it "uses the CDN for double-sided backs" do
      meta = ArkhamDbHelper.build_card_meta("01001", "double_sided" => true, "backimagesrc" => "/bundles/cards/01001b.png", "faction_code" => "guardian")
      expect(meta[:back_image_url]).to eq("https://cdn.arkham.build/optimized/01001b.webp")
    end

    it "maps a CDN URL to its ArkhamDB fallback" do
      expect(ArkhamDbHelper.arkhamdb_fallback_url("https://cdn.arkham.build/optimized/01001b.webp"))
        .to eq("https://arkhamdb.com/bundles/cards/01001b.png")
    end
  end

  it "has no fallback for ArkhamDB URLs" do
    expect(ArkhamDbHelper.arkhamdb_fallback_url("https://arkhamdb.com/bundles/cards/01001.png")).to be_nil
  end
end
