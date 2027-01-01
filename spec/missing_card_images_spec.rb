require "rails_helper"

# Cards whose image can't be loaded are left blank in the PDF. The run records
# which ones and why (PdfHelper.missing_images), the job stores them as
# warnings on the PdfJob, and the status endpoint returns them for the UI.
RSpec.describe "missing card images" do
  let(:url) { "https://cdn.arkham.build/optimized/08011.webp" }

  describe "PdfHelper" do
    let(:files) { [] }

    after { files.each { |f| f.close! rescue nil } }

    def generate(cards)
      files << (file = PdfHelper.generate(cards, "LETTER", job_id: "spec-#{SecureRandom.hex(4)}") { })
      file
    end

    it "still builds the PDF, counts blank slots per source, and fetches each missing image only once" do
      allow(CardImageCache).to receive(:fetch).and_return(nil)
      allow(CardImageCache).to receive(:last_error).and_return("image not found on the card image servers (HTTP 404)")

      file = generate({ url => 3 })

      expect(HexaPDF::Document.open(file.path).pages.count).to eq 1
      expect(CardImageCache).to have_received(:fetch).once
      expect(PdfHelper.take_missing_images).to eq(
        url => { reason: "image not found on the card image servers (HTTP 404)", count: 3 }
      )
    end

    it "reports an unreadable local image with its own reason" do
      generate({ "/no/such/file.png" => 1 })
      missing = PdfHelper.take_missing_images
      expect(missing.keys).to eq [ "/no/such/file.png" ]
      expect(missing.values.first[:reason]).to match(/could not be read/)
    end

    it "starts each run with a clean slate and clears once taken" do
      allow(CardImageCache).to receive(:fetch).and_return(nil)
      generate({ url => 1 })
      expect(PdfHelper.take_missing_images).not_to be_empty
      expect(PdfHelper.take_missing_images).to be_empty

      generate({ url => 1 })
      generate({ "/no/such/file.png" => 1 })
      expect(PdfHelper.take_missing_images.keys).to eq [ "/no/such/file.png" ]
    end
  end

  describe "CardImageCache.last_error" do
    let(:dir) { Dir.mktmpdir("cache_spec") }

    before { stub_const("CardImageCache::CACHE_DIR", Pathname.new(dir)) }

    after { FileUtils.rm_rf(dir) }

    def http_error(status_line)
      OpenURI::HTTPError.new(status_line, StringIO.new)
    end

    it "explains a 404" do
      allow(URI).to receive(:open).and_raise(http_error("404 Not Found"))
      expect(CardImageCache.fetch("https://arkhamdb.com/bundles/cards/99999.png")).to be_nil
      expect(CardImageCache.last_error).to match(/not found.*404/)
    end

    it "explains other server errors and unexpected failures" do
      allow(URI).to receive(:open).and_raise(http_error("503 Service Unavailable"))
      CardImageCache.fetch("https://arkhamdb.com/bundles/cards/99998.png")
      expect(CardImageCache.last_error).to match(/server error.*503/)

      allow(URI).to receive(:open).and_raise(Net::ReadTimeout)
      CardImageCache.fetch("https://arkhamdb.com/bundles/cards/99997.png")
      expect(CardImageCache.last_error).to match(/could not be downloaded/)
    end

    it "is cleared by a successful fetch" do
      allow(URI).to receive(:open).and_raise(http_error("404 Not Found"))
      CardImageCache.fetch("https://arkhamdb.com/bundles/cards/99999.png")
      allow(URI).to receive(:open).and_yield(StringIO.new("PNGDATA"))
      CardImageCache.fetch("https://arkhamdb.com/bundles/cards/00001.png")
      expect(CardImageCache.last_error).to be_nil
    end
  end

  describe "GeneratePdfFromCardListJob" do
    let(:fake_pdf) { instance_double(Tempfile, path: "/tmp/fake.pdf", close!: nil) }

    before do
      allow(PdfHelper).to receive(:generate).and_return(fake_pdf)
      allow(PdfStorage).to receive(:store).and_return("local:test.pdf")
      allow(ArkhamDbHelper).to receive(:warm_card_meta_cache)
      allow(ArkhamDbHelper).to receive(:resolve_back_url).and_return("back.png")
      allow(Rails.logger).to receive(:warn)
    end

    def run(params = { "card_ids" => %w[01024], "print_backs" => false })
      pdf_job = PdfJob.create!(status: "pending")
      GeneratePdfFromCardListJob.new.perform(pdf_job.id, params)
      PdfJob.find(pdf_job.id)
    end

    it "stores one warning per missing card and logs a single summary line" do
      allow(PdfHelper).to receive(:take_missing_images).and_return(
        url => { reason: "image not found on the card image servers (HTTP 404)", count: 2 }
      )

      job = run

      expect(job.status).to eq "completed"
      expect(job.warnings).to eq [
        { "card" => "08011", "copies" => 2, "reason" => "image not found on the card image servers (HTTP 404)" }
      ]
      expect(Rails.logger).to have_received(:warn).with(/completed with 1 card\(s\) missing from the PDF: 08011 x2 \(image not found/)
    end

    it "merges a card's front and back sources into one warning" do
      allow(PdfHelper).to receive(:take_missing_images).and_return(
        "https://cdn.arkham.build/optimized/08011.webp" => { reason: "r", count: 1 },
        "https://arkhamdb.com/bundles/cards/08011.png" => { reason: "r", count: 2 }
      )
      expect(run.warnings).to eq [ { "card" => "08011", "copies" => 3, "reason" => "r" } ]
    end

    it "stores no warnings and logs nothing extra when every image loaded" do
      allow(PdfHelper).to receive(:take_missing_images).and_return({})
      expect(run.warnings).to eq []
      expect(Rails.logger).not_to have_received(:warn).with(/missing from the PDF/)
    end
  end

  describe "PdfJob persistence" do
    it "round-trips warnings and treats records without them as empty" do
      warnings = [ { "card" => "08011", "copies" => 1, "reason" => "x" } ]
      job = PdfJob.create!(status: "completed", warnings: warnings)
      expect(PdfJob.find(job.id).warnings).to eq warnings
      expect(PdfJob.create!(status: "pending").then { |j| PdfJob.find(j.id).warnings }).to eq []
    end
  end

  describe "GET /pdf_jobs/:id", type: :request do
    it "returns the warnings" do
      host! "arkhamprint.xyz"
      warnings = [ { "card" => "08011", "copies" => 1, "reason" => "x" } ]
      job = PdfJob.create!(status: "completed", warnings: warnings)
      get "/pdf_jobs/#{job.id}"
      expect(response.parsed_body["warnings"]).to eq warnings
    end
  end
end
