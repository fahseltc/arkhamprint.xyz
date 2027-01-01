require "rails_helper"
require_relative "../lib/reject_probes_middleware"

RSpec.describe RejectProbesMiddleware do
  let(:app) { ->(_env) { [ 200, {}, [ "ok" ] ] } }
  let(:middleware) { described_class.new(app) }

  def call(path, extra = {})
    middleware.call({ "PATH_INFO" => path, "REQUEST_METHOD" => "GET", "REMOTE_ADDR" => "10.0.0.1" }.merge(extra))
  end

  before { allow(Rails.logger).to receive(:info) }

  [
    "/wp-login.php", "/index.php", "/xmlrpc.php", "/.env", "/.git/config", "/phpmyadmin/",
    "//site/wp-includes/wlwmanifest.xml", "/cms/wp-includes/wlwmanifest.xml", "/a//wp-admin/x", "/webshell", "/shell.txt",
    "/travis/.env", "/config/app/.env", "/.aws/credentials", "/.npmrc", "/.config/gcloud/application_default_credentials.json",
    "/docker-compose.prod.yml", "/config/secrets.yml", "/service-account.json", "/firebase-adminsdk.json", "/gcp-key.json",
    "/config.json", "/config/config.json", "/env-config.js", "/runtime-config.js", "/package.json", "/appsettings.json",
    "/swagger.json", "/openapi.json", "/webpack-manifest.json", "/manifest.json", "/ngsw.json", "/.vite/manifest.json",
    "/.well-known/openid-configuration", "/security.txt", "/gtm.js", "/sw.js", "/phpinfo.php.bak", "/phpinfo", "/_profiler/phpinfo",
    "/register", "/admin", "/users/sign_up", "/contact-us", "/graphql"
  ].each do |path|
    it "rejects #{path} with a bare 404 and one log line" do
      status, _headers, body = call(path)
      expect(status).to eq 404
      expect(body).to be_empty
      expect(Rails.logger).to have_received(:info).once.with(/\ARejected probe GET #{Regexp.escape(path.inspect)} from "10\.0\.0\.1"\z/)
    end
  end

  [ "/", "/pdf_jobs", "/pdf_jobs/abc/download", "/faq", "/changelog", "/up", "/shellfish", "/robots.txt", "/logo.jpeg", "/icon.png", "/assets/application-38c4a52a.js", "/pdf_jobs/abc", "/administrator-guide" ].each do |path|
    it "passes #{path} through without logging" do
      expect(call(path).first).to eq 200
      expect(Rails.logger).not_to have_received(:info)
    end
  end

  [ "/favicon.ico", "/apple-touch-icon.png", "/apple-touch-icon-precomposed.png", "/sitemap.xml", "/ads.txt", "/assets/application-38c4a52a.js.map" ].each do |path|
    it "404s #{path} silently (benign request, no log line)" do
      expect(call(path).first).to eq 404
      expect(Rails.logger).not_to have_received(:info)
    end
  end

  it "prefers the Cloudflare client IP, then X-Forwarded-For" do
    call("/x.php", "HTTP_CF_CONNECTING_IP" => "1.1.1.1", "HTTP_X_FORWARDED_FOR" => "2.2.2.2")
    call("/x.php", "HTTP_X_FORWARDED_FOR" => "2.2.2.2, 3.3.3.3")
    expect(Rails.logger).to have_received(:info).with(/from "1\.1\.1\.1"/)
    expect(Rails.logger).to have_received(:info).with(/from "2\.2\.2\.2"/)
  end

  it "escapes control characters in the logged path" do
    call("/evil\n[fake log].php")
    expect(Rails.logger).to have_received(:info).with(/\\n/)
  end

  it "truncates very long paths in the log line" do
    call("/#{'a' * 500}.php")
    expect(Rails.logger).to have_received(:info).once.with(satisfy { |m| m.length < 300 })
  end
end
