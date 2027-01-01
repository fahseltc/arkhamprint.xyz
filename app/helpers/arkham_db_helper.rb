module ArkhamDbHelper
  # Raised when a deck can't be loaded from ArkhamDB as JSON — e.g. an
  # unpublished deck that isn't set to public. Carries a user-facing message.
  class DeckNotAvailableError < StandardError; end

  # In-process cache for card metadata. ArkhamDB card data is immutable once
  # published so this never needs invalidation — it persists for the lifetime
  # of the process. Keyed by card_id string, values are a hash:
  #   { double_sided: bool, back_image_url: String|nil, faction_code: String }
  # Mutex protects against concurrent threads populating the same entry.
  CARD_META_CACHE = {}
  CARD_META_MUTEX = Mutex.new

  # ArkhamDB exposes two deck endpoints with the SAME response shape:
  #   - "decklist" — a PUBLISHED deck (/decklist/view/<id>). This is the normal
  #     case and the historical default.
  #   - "deck"     — an UNPUBLISHED deck the owner has set to public in their
  #     ArkhamDB settings (/deck/view/<id>). Needed for decks that can't be
  #     published because they're currently invalid. See issue #153.
  # Anything else falls back to "decklist".
  DECK_API_PATHS = {
    "decklist" => "https://arkhamdb.com/api/public/decklist/",
    "deck"     => "https://arkhamdb.com/api/public/deck/"
  }.freeze

  # Returns { cards: { card_id => quantity }, investigator_code: String|nil }.
  # The investigator card is always included in cards (added once as its front
  # id; its back is resolved via double_sided metadata — see resolve_back_url).
  # deck_type selects the ArkhamDB endpoint (see DECK_API_PATHS).
  def self.fetch_deck(deck_id, deck_type = "decklist")
    api_base = DECK_API_PATHS.fetch(deck_type.to_s, DECK_API_PATHS["decklist"])
    # Use the parsed body: HTTParty::Response delegates [] to it, but
    # is_a?(Hash) on the Response wrapper itself is always false.
    http_response = HTTParty.get(api_base + deck_id.to_s)
    response = http_response.parsed_response

    # When a deck can't be served as JSON — most commonly a /deck/view/ id whose
    # owner hasn't set it to public — ArkhamDB returns an HTML page instead of a
    # deck object. HTTParty parses that into a String (not a Hash), so "slots"
    # is nil. Fail with a clear, user-facing message rather than a NoMethodError
    # deep in the pipeline. See issue #153.
    unless response.is_a?(Hash) && response["slots"].is_a?(Hash)
      Rails.logger.warn("ArkhamDB deck fetch failed deck=#{deck_id} type=#{deck_type} http=#{http_response.code} content_type=#{http_response.headers["content-type"].inspect}")
      raise DeckNotAvailableError,
            "Deck #{deck_id} could not be loaded from ArkhamDB. If it's an " \
            "unpublished deck, make sure it's set to public in your ArkhamDB settings."
    end

    # Extract only what's needed before dropping the response object
    slots = response["slots"].compact.reject { |id, _quantity| id == "01000" }
    investigator_code = response["investigator_code"]
    response = nil # allow GC to reclaim the full parsed response body

    cards = investigator_code ? { investigator_code => 1 }.merge(slots) : slots

    { cards: cards, investigator_code: investigator_code }
  end

  # Backwards-compatible accessor returning only the { card_id => quantity } hash.
  def self.get_cards_from_deck_id(deck_id, deck_type = "decklist")
    cards = fetch_deck(deck_id, deck_type)[:cards]
    Rails.logger.info(cards)
    cards
  end

  # --- Scenario index -------------------------------------------------------
  #
  # scenarios.json is static bundled config (the campaign/scenario dropdown
  # index). It's read on every home page load and every scenario job, so parse
  # it once and memoize for the process lifetime rather than re-reading from
  # disk each time.
  SCENARIOS_PATH = Rails.root.join("data", "scenarios.json")
  # Per-campaign encounter-card files named by the "file" field in the index.
  CAMPAIGNS_DIR = Rails.root.join("data", "campaigns")

  def self.scenarios_index
    @scenarios_index ||= JSON.parse(File.read(SCENARIOS_PATH))
  end

  # --- Bonded cards ---------------------------------------------------------
  #
  # "Bonded" cards (Dream-Eaters mechanic) are set aside with a deck rather than
  # listed in it, so ArkhamDB's deck API never returns them. The card DB also
  # only links one way (a bonded card knows its parent, not vice versa), so
  # there's no live query for "what does this deck card bond to". Instead we ship
  # a static index generated from the full card list, keyed by PARENT card code:
  #   { "05313" => [ { "code" => "05314", "quantity" => 3, "name" => "..." } ] }
  # Regenerate it with `rake bonded:refresh` when new bonded cards release.
  BONDED_CARDS_PATH = Rails.root.join("config", "bonded_cards.json")

  # Given a deck's card ids, returns { bonded_card_id => quantity } for every
  # bonded card whose parent is present in the deck. Empty hash if none.
  def self.bonded_cards_for(card_ids)
    index = bonded_index
    return {} if index.empty?

    result = Hash.new(0)
    card_ids.each do |code|
      Array(index[code]).each do |bonded|
        result[bonded["code"]] += bonded["quantity"].to_i
      end
    end

    Rails.logger.info("Bonded cards resolved: #{result}") unless result.empty?
    result
  end

  # Loads and memoizes the static bonded-card index. Returns {} if the file is
  # missing or unreadable, so a bonded lookup is a silent no-op rather than
  # breaking PDF generation.
  def self.bonded_index
    return @bonded_index if defined?(@bonded_index) && @bonded_index

    @bonded_index =
      begin
        JSON.parse(File.read(BONDED_CARDS_PATH))
      rescue StandardError => e
        Rails.logger.warn("Could not load bonded_cards.json: #{e.message}; bonded cards will be skipped")
        {}
      end
  end

  def self.get_card(card_id)
    card_api = "https://arkhamdb.com/api/public/card/"
    response = HTTParty.get(card_api + card_id.to_s)
    if response.code == 200
      response
    else
      Rails.logger.error("ArkhamDB card lookup failed card=#{card_id} http=#{response.code} url=#{card_api}#{card_id}; using fallback metadata")
      nil
    end
  end

  # Returns back-side information for a card, using a process-level cache so
  # repeated jobs never re-fetch the same card. Falls back gracefully if the
  # API is unreachable.
  #
  # Returns:
  #   {
  #     double_sided:    true | false,
  #     back_image_url:  "https://arkhamdb.com/bundles/cards/01001b.png" | nil,
  #     faction_code:    "guardian" | "mythos" | etc.
  #   }
  def self.get_card_back_info(card_id)
    # Fast path — already cached
    cached = CARD_META_CACHE[card_id]
    return cached if cached

    CARD_META_MUTEX.synchronize do
      # Re-check inside the lock in case another thread populated it first
      return CARD_META_CACHE[card_id] if CARD_META_CACHE[card_id]

      # Bundled snapshot first (config/card_meta.json); only cards newer than
      # the snapshot fall through to a live ArkhamDB request.
      source = bundled_card_meta[card_id]
      if source
        Rails.logger.debug("CardMetaCache bundled: #{card_id}")
      else
        Rails.logger.debug("CardMetaCache miss: #{card_id}")
        source = get_card(card_id)
      end
      meta = if source
        build_card_meta(card_id, source)
      else
        # API error — store a safe fallback so we don't hammer a broken endpoint
        { double_sided: false, back_image_url: nil, faction_code: "neutral" }
      end

      CARD_META_CACHE[card_id] = meta
      meta
    end
  end

  # Normalizes ArkhamDB card fields ("double_sided", "backimagesrc",
  # "faction_code") from either the live API or the bundled snapshot.
  def self.build_card_meta(card_id, data)
    double_sided   = data["double_sided"] == true
    raw_back_src   = data["backimagesrc"]
    back_image_url = if double_sided && raw_back_src.present?
      if Rails.application.config.card_image_source == :arkham_build
        get_card_image_url("#{card_id}b")
      else
        "https://arkhamdb.com#{raw_back_src}"
      end
    end
    { double_sided: double_sided, back_image_url: back_image_url, faction_code: data["faction_code"].to_s }
  end

  # --- Bundled card metadata ------------------------------------------------
  #
  # config/card_meta.json is a snapshot of the three fields above for every
  # ArkhamDB card (player + encounter), so jobs don't need one ArkhamDB request
  # per card. Regenerate with `bin/rails card_meta:refresh` when new cards
  # release; cards missing from it are fetched live as before. Loaded lazily
  # (inside CARD_META_MUTEX) and kept for the process lifetime, ~1-2MB.
  CARD_META_PATH = Rails.root.join("config", "card_meta.json")

  def self.bundled_card_meta
    @bundled_card_meta ||=
      begin
        JSON.parse(File.read(CARD_META_PATH)).fetch("cards")
      rescue StandardError => e
        Rails.logger.warn("Could not load card_meta.json: #{e.message}; card metadata will be fetched live")
        {}
      end
  end

  # Pre-fetches metadata for many cards concurrently so the per-card
  # resolve_back_url calls that follow all hit the warm cache instantly.
  # The API calls are IO-bound (waiting on ArkhamDB), so running them in a
  # bounded thread pool collapses N serial round-trips into roughly the time
  # of the slowest single call.
  #
  # Yields (completed_count, total_count) after each fetch if a block is given,
  # so callers can drive a progress indicator during the warm-up phase.
  def self.warm_card_meta_cache(card_ids, max_threads: 8)
    uncached = card_ids.uniq.reject { |id| CARD_META_CACHE.key?(id) }
    total    = uncached.size
    return if total.zero?

    Rails.logger.info("Warming card meta cache: #{total} uncached card(s)")
    completed = 0
    completed_mutex = Mutex.new
    queue = Queue.new
    uncached.each { |id| queue << id }

    workers = Array.new([ max_threads, total ].min) do
      Thread.new do
        until queue.empty?
          card_id = queue.pop(true) rescue nil
          break unless card_id
          get_card_back_info(card_id) # populates CARD_META_CACHE
          completed_mutex.synchronize do
            completed += 1
            yield(completed, total) if block_given?
          end
        end
      end
    end
    workers.each(&:join)
    Rails.logger.info("Card meta cache warmed: #{total} card(s)")
  end

  # Resolves the correct back image URL for a card:
  #   - If the card is double-sided, returns the ArkhamDB back image URL
  #   - Otherwise returns the local faction card-back asset path
  def self.resolve_back_url(card_id)
    meta = get_card_back_info(card_id)
    if meta[:double_sided] && meta[:back_image_url]
      meta[:back_image_url]
    elsif (linked_back = linked_back_code(card_id))
      get_card_image_url(linked_back)
    else
      CardBackHelper.path_for(meta[:faction_code])
    end
  end

  # ArkhamDB stores some two-sided cards (e.g. Lily Chen's Discipline asset,
  # 08011) as two linked entries, "08011a" and "08011b", with no plain "08011".
  # Returns the "a" code for a bare 5-digit code that only exists that way, and
  # the code unchanged otherwise (including when the bundled snapshot is
  # unavailable).
  def self.canonical_card_code(code)
    return code unless code.to_s.match?(/\A\d{5}\z/)

    meta = bundled_card_meta
    return code if meta.key?(code) || !meta.key?("#{code}a")

    "#{code}a"
  end

  # For an "a" card whose "b" side is its own ArkhamDB entry, the "b" code
  # (that card's real reverse); nil for every other card.
  def self.linked_back_code(card_id)
    return nil unless card_id.to_s.match?(/\A\d{5}a\z/)

    back = "#{card_id.to_s.chomp('a')}b"
    bundled_card_meta.key?(back) ? back : nil
  end

  ARKHAM_BUILD_IMAGE_BASE = "https://cdn.arkham.build/optimized/".freeze
  ARKHAMDB_IMAGE_BASE     = "https://arkhamdb.com/bundles/cards/".freeze

  # Image URL for a card id (e.g. "01001" or "01001b"), per the configured
  # source (config.card_image_source, set via CARD_IMAGE_SOURCE).
  def self.get_card_image_url(card_id)
    if Rails.application.config.card_image_source == :arkham_build
      "#{ARKHAM_BUILD_IMAGE_BASE}#{card_id}.webp"
    else
      "#{ARKHAMDB_IMAGE_BASE}#{card_id}.png"
    end
  end

  # ArkhamDB equivalent of a cdn.arkham.build URL, used as a fetch fallback
  # when the CDN doesn't have a card. Returns nil for any other URL.
  def self.arkhamdb_fallback_url(url)
    return nil unless url.to_s.start_with?(ARKHAM_BUILD_IMAGE_BASE)
    "#{ARKHAMDB_IMAGE_BASE}#{File.basename(url, '.*')}.png"
  end

  def self.get_all_cards
    HTTParty.get("https://arkhamdb.com/api/public/cards/")
  end
end
