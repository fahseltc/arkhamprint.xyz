require "rails_helper"

# PdfStorage specs. The S3 examples use aws-sdk's built-in stubbed client, so
# the real aws-sdk-s3 request building and URL signing run (and break loudly on
# an incompatible aws-sdk bump) without any network or credentials.
RSpec.describe PdfStorage do
  let(:job_id) { "storage-spec-#{SecureRandom.hex(4)}" }
  let(:source) do
    Tempfile.new([ "storage_spec", ".pdf" ]).tap do |f|
      f.binmode
      f.write("%PDF-1.4 fake")
      f.flush
    end
  end

  after do
    source.close!
    FileUtils.rm_f(PdfStorage::LOCAL_DIR.join("#{job_id}.pdf"))
  end

  describe "local backend" do
    before { allow(described_class).to receive(:mode).and_return(:local) }

    it "copies the PDF into the output directory and returns a local: sentinel" do
      file_url = described_class.store(job_id, source.path)

      expect(file_url).to eq("local:#{job_id}.pdf")
      expect(File.binread(described_class.local_path_for(file_url))).to eq("%PDF-1.4 fake")
    end

    it "resolves retrieve_url to the local path" do
      file_url = described_class.store(job_id, source.path)

      expect(described_class.retrieve_url(file_url)).to eq(described_class.local_path_for(file_url))
    end

    it "keeps resolved paths inside the output directory" do
      path = described_class.local_path_for("local:../../../etc/passwd")

      expect(path).to eq(PdfStorage::LOCAL_DIR.join("passwd").to_s)
    end
  end

  describe "S3 backend" do
    let(:client) do
      Aws::S3::Client.new(
        region: "us-west-2",
        credentials: Aws::Credentials.new("AKIDEXAMPLE", "secret"),
        stub_responses: true
      )
    end

    around do |example|
      saved = ENV.to_h.slice("AWS_REGION", "AWS_BUCKET")
      ENV["AWS_REGION"] = "us-west-2"
      ENV["AWS_BUCKET"] = "spec-bucket"
      example.run
    ensure
      %w[AWS_REGION AWS_BUCKET].each { |k| saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k) }
    end

    before do
      allow(described_class).to receive(:mode).and_return(:s3)
      require "aws-sdk-s3"
      allow(Aws::S3::Client).to receive(:new).and_return(client)
    end

    it "uploads the PDF privately under the deck key and returns that key" do
      uploaded = nil
      client.stub_responses(:put_object, ->(context) { uploaded = context.params; {} })

      key = described_class.store(job_id, source.path)

      expect(key).to eq("uploads/pdf/deck_#{job_id}.pdf")
      expect(uploaded).to include(
        bucket: "spec-bucket", key: key, content_type: "application/pdf", acl: "private"
      )
    end

    it "builds a short-lived presigned GET URL" do
      url = described_class.retrieve_url("uploads/pdf/deck_abc.pdf")
      uri = URI.parse(url)
      query = URI.decode_www_form(uri.query).to_h

      expect(uri.host).to include("spec-bucket")
      expect(uri.path).to end_with("uploads/pdf/deck_abc.pdf")
      expect(query["X-Amz-Expires"]).to eq("300")
      expect(query).to have_key("X-Amz-Signature")
    end
  end
end
