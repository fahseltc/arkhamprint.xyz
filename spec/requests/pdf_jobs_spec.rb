require "rails_helper"

# Request specs: drive the real Rails stack (Rack, routing, controllers, JSON
# rendering, send_file, redirects) the way a browser does. They are the guard
# against a rails/rack/puma/propshaft bump breaking request handling. Job
# execution itself is covered in generate_pdf_jobs_spec.rb.
RSpec.describe "PDF jobs API", type: :request do
  let(:enqueued) { double("enqueued job", job_id: "active-job-1") }

  # config.hosts only allows the real hostnames (see config/application.rb), so
  # the default "www.example.com" would be rejected with 403.
  before { host! "arkhamprint.xyz" }

  describe "pages" do
    it "answers the health check" do
      get "/up"
      expect(response).to have_http_status(:ok)
    end

    {
      "/" => "home page",
      "/faq" => "FAQ page",
      "/changelog" => "changelog page"
    }.each do |path, name|
      it "renders the #{name}" do
        get path
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/html")
      end
    end
  end

  describe "POST /pdf_jobs" do
    before do
      allow(GeneratePdfFromDeckJob).to receive(:perform_later).and_return(enqueued)
      allow(GeneratePdfFromCardListJob).to receive(:perform_later).and_return(enqueued)
      allow(GeneratePdfFromScenarioJob).to receive(:perform_later).and_return(enqueued)
    end

    it "creates a pending job and enqueues the deck job for a deck_id" do
      post "/pdf_jobs", params: { deck_id: "48985", print_backs: "true" }

      body = response.parsed_body
      expect(response).to have_http_status(:ok)
      expect(body["status"]).to eq("pending")
      expect(GeneratePdfFromDeckJob).to have_received(:perform_later)
        .with(body["pdf_job_id"], hash_including("deck_id" => "48985", "print_backs" => "true"))
      expect(PdfJob.find(body["pdf_job_id"]).job_jid).to eq("active-job-1")
    end

    it "enqueues the card list job when card_ids are given" do
      post "/pdf_jobs", params: { card_ids: %w[01025 01026] }

      expect(response).to have_http_status(:ok)
      expect(GeneratePdfFromCardListJob).to have_received(:perform_later)
        .with(anything, hash_including("card_ids" => %w[01025 01026]))
      expect(GeneratePdfFromDeckJob).not_to have_received(:perform_later)
    end

    it "enqueues the scenario job when a scenario_title is given" do
      post "/pdf_jobs", params: { scenario_title: "The Gathering", campaign_file: "03_night.json" }

      expect(response).to have_http_status(:ok)
      expect(GeneratePdfFromScenarioJob).to have_received(:perform_later)
        .with(anything, hash_including("scenario_title" => "The Gathering"))
    end

    it "drops parameters that are not on the permit list" do
      post "/pdf_jobs", params: { deck_id: "1", admin: "true" }

      expect(GeneratePdfFromDeckJob).to have_received(:perform_later)
        .with(anything, satisfy { |p| !p.key?("admin") })
    end
  end

  describe "GET /pdf_jobs/:id" do
    it "reports status and progress" do
      job = PdfJob.create!(status: "pending", current_progress: 3, max_progress: 9)

      get "/pdf_jobs/#{job.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "id" => job.id, "status" => "pending", "current_progress" => 3, "max_progress" => 9
      )
    end

    it "returns 404 JSON for an unknown job" do
      get "/pdf_jobs/#{SecureRandom.uuid}"

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["status"]).to eq("failed")
    end
  end

  describe "POST /pdf_jobs/:id/cancel" do
    it "cancels a pending job" do
      job = PdfJob.create!(status: "pending")

      post "/pdf_jobs/#{job.id}/cancel"

      expect(response.parsed_body["status"]).to eq("cancelled")
      expect(PdfJob.find(job.id).status).to eq("cancelled")
    end

    %w[completed failed cancelled].each do |final|
      it "leaves a #{final} job unchanged" do
        job = PdfJob.create!(status: final)

        post "/pdf_jobs/#{job.id}/cancel"

        expect(response.parsed_body["status"]).to eq(final)
      end
    end

    it "returns 404 for an unknown job" do
      post "/pdf_jobs/#{SecureRandom.uuid}/cancel"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /pdf_jobs/:id/download" do
    let(:filename) { "request_spec_#{SecureRandom.hex(4)}.pdf" }
    let(:local_file) { PdfStorage::LOCAL_DIR.join(filename) }

    after { FileUtils.rm_f(local_file) }

    it "is 404 until the job has completed" do
      job = PdfJob.create!(status: "pending", file_url: "local:#{filename}")

      get "/pdf_jobs/#{job.id}/download"

      expect(response).to have_http_status(:not_found)
    end

    it "sends a locally stored PDF as an attachment" do
      FileUtils.mkdir_p(PdfStorage::LOCAL_DIR)
      File.binwrite(local_file, "%PDF-1.4 fake")
      job = PdfJob.create!(status: "completed", file_url: "local:#{filename}")

      get "/pdf_jobs/#{job.id}/download"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
      expect(response.headers["Content-Disposition"]).to include("attachment", "arkhamprint_#{job.id}.pdf")
      expect(response.body).to eq("%PDF-1.4 fake")
    end

    it "is 404 when the local file is gone" do
      job = PdfJob.create!(status: "completed", file_url: "local:#{filename}")

      get "/pdf_jobs/#{job.id}/download"

      expect(response).to have_http_status(:not_found)
    end

    it "cannot be tricked into serving files outside the output directory" do
      job = PdfJob.create!(status: "completed", file_url: "local:../../Gemfile")

      get "/pdf_jobs/#{job.id}/download"

      expect(response).to have_http_status(:not_found)
    end

    it "redirects an S3 key to a presigned URL" do
      allow(PdfStorage).to receive(:presigned_url).with("uploads/pdf/deck_abc.pdf")
                                                  .and_return("https://example-bucket.s3.amazonaws.com/signed")
      job = PdfJob.create!(status: "completed", file_url: "uploads/pdf/deck_abc.pdf")

      get "/pdf_jobs/#{job.id}/download"

      expect(response).to redirect_to("https://example-bucket.s3.amazonaws.com/signed")
    end

    it "redirects a legacy absolute URL straight through" do
      job = PdfJob.create!(status: "completed", file_url: "https://legacy.example.com/a.pdf")

      get "/pdf_jobs/#{job.id}/download"

      expect(response).to redirect_to("https://legacy.example.com/a.pdf")
    end
  end
end
