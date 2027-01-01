# Middleware that short-circuits common automated scanner probes before they
# reach the Rails router. Returns a bare 404 with no body, and writes ONE log
# line per rejected probe ("Rejected probe GET "/x.php" from "1.2.3.4"") instead
# of Rails' multi-line "Started GET ... RoutingError ... backtrace" output.
# Because it sits ahead of Rails::Rack::Logger, rejected requests never get the
# usual request logging at all.
#
# Patterns come from real production logs (Render, Dec 2026 - Jan 2027):
# WordPress and PHP scanners, ".env" hunts under dozens of directory names,
# cloud-credential and config-file guesses, framework manifests, swagger/
# openapi, backup-file suffixes, and generic "try common app pages" crawlers.
class RejectProbesMiddleware
  # Paths ending in .php will never exist on a Rails app.
  PHP_EXTENSION = /\.php(\?.*)?$/i.freeze

  # Scanner paths, matched on a path SEGMENT boundary anywhere in the path so
  # that mounted-prefix variants such as "//site/wp-includes/x.xml",
  # "/cms/wp-admin/" or "/travis/.env" are caught too.
  SCANNER_PATTERNS = [
    # WordPress / PHP tooling
    %r{/wp-},
    %r{/wordpress},
    %r{/wp_},
    %r{/xmlrpc},
    %r{/wlwmanifest\.xml\z}i,
    %r{/phpmyadmin}i,
    %r{/pma/}i,
    %r{/(phpinfo|_profiler|_environment)}i,
    %r{\A/admin/config},
    %r{/(web)?shell(/|\.|\z)}i,
    # Dotfiles and VCS / cloud config directories ("/.env", "/x/.env", "/.aws/..")
    %r{/\.(env|git|svn|aws|npmrc|config|ssh|docker|htaccess|htpasswd|ds_store|vscode|idea|vite)(/|\.|\z)}i,
    # Config, credential and deployment files
    %r{/docker-compose[^/]*\.ya?ml\z}i,
    %r{/dockerfile\z}i,
    %r{/secrets?\.ya?ml\z}i,
    %r{/appsettings[^/]*\.json\z}i,
    %r{/application_default_credentials\.json\z}i,
    %r{/(service-account|credentials|auth|key|keyfile|sa)\.json\z}i,
    %r{/(firebase|gcp|google)[-\w]*\.json\z}i,
    %r{/(config|settings)\.(json|ya?ml)\z}i,
    %r{/(config|env|env-config|runtime-config)\.js\z}i,
    %r{/(package(-lock)?|composer)\.(json|lock)\z}i,
    # API docs and framework build manifests
    %r{/(swagger[^/]*|openapi)\.json\z}i,
    %r{/(webpack-|mix-|asset-|build-)?manifest\.json\z}i,
    %r{/ngsw\.json\z},
    %r{/\.well-known/(openid-configuration|assetlinks\.json|apple-app-site-association|security\.txt)\z}i,
    %r{/security\.txt\z}i,
    # Analytics and service-worker scripts this app doesn't serve
    %r{/(gtm|gtag|analytics|sw|service-worker)\.js\z}i,
    # Backup / archive leftovers ("/phpinfo.php.bak", "/db.sql", "/x~")
    %r{\.(bak|old|save|orig|swp|sql|zip|tar|gz)\z}i,
    %r{~\z},
    # Generic "try common pages" crawlers. Exact paths only; /faq, /changelog
    # and /pdf_jobs are real routes and are not listed.
    %r{\A/(admin|regist(er|ration)|signup|sign-up|sign_up|subscribe|join|dashboard|orders|products|tickets|users|
           contact(-us)?|about(-us)?|newsletter|support|list|results|search|posts|articles|events|news|blog|items|
           members|reports|tasks|services|projects|graphql|info|auth/signup|user/register|users/sign_up|
           account/register)/?\z}xi
  ].freeze

  # Requests browsers and tools make for real reasons that this app doesn't
  # serve: 404 them without a log line (they are not attacks, just noise).
  QUIET_PATTERNS = [
    %r{\A/favicon\.ico\z}i,
    %r{\A/apple-touch-icon[^/]*\.png\z}i,
    %r{\A/sitemap\.xml\z}i,
    %r{\A/ads\.txt\z}i,
    %r{\.map\z}i # browser devtools asking for JS/CSS source maps
  ].freeze

  NOT_FOUND = [ 404, { "content-type" => "text/plain", "content-length" => "0" }, [] ].freeze
  MAX_LOGGED_PATH = 200

  def initialize(app)
    @app = app
  end

  def call(env)
    raw_path = env["PATH_INFO"].to_s
    # Collapse repeated slashes ("//site//x") so they can't dodge the patterns.
    path = raw_path.squeeze("/")

    if quiet?(path)
      NOT_FOUND
    elsif probe?(path)
      log_rejection(env, raw_path)
      NOT_FOUND
    else
      @app.call(env)
    end
  end

  private

  def probe?(path)
    PHP_EXTENSION.match?(path) || SCANNER_PATTERNS.any? { |pattern| pattern.match?(path) }
  end

  def quiet?(path)
    QUIET_PATTERNS.any? { |pattern| pattern.match?(path) }
  end

  # Attacker-controlled values go through #inspect so control characters and
  # newlines can't forge log lines.
  def log_rejection(env, raw_path)
    Rails.logger.info(
      "Rejected probe #{env['REQUEST_METHOD']} #{raw_path[0, MAX_LOGGED_PATH].inspect} from #{client_ip(env).inspect}"
    )
  end

  # Behind Cloudflare and Render the socket address is a proxy; prefer the
  # original client address headers.
  def client_ip(env)
    env["HTTP_CF_CONNECTING_IP"].presence ||
      env["HTTP_X_FORWARDED_FOR"].to_s.split(",").first&.strip.presence ||
      env["REMOTE_ADDR"]
  end
end
