require "json"
require "net/http"
require "uri"

namespace :card_meta do
  # Writes config/card_meta.json: double_sided / backimagesrc / faction_code for
  # every ArkhamDB card (player + encounter), read by
  # ArkhamDbHelper.get_card_back_info so jobs skip per-card API calls. Commit
  # the result. Re-run when a new pack releases; until then, new cards are
  # simply fetched live.
  desc "Regenerate config/card_meta.json from the full ArkhamDB card list"
  task refresh: :environment do
    uri = URI("https://arkhamdb.com/api/public/cards/?encounter=1")
    puts "Fetching full card list (player + encounter) from #{uri}..."
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120) { |http| http.get(uri.request_uri) }
    abort "ArkhamDB returned HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)
    cards = JSON.parse(res.body)

    # Keep only the fields get_card_back_info uses, and drop defaults
    # (false / nil) to keep the file small.
    meta = cards.filter_map do |c|
      next unless c["code"]
      entry = { "faction_code" => c["faction_code"].to_s }
      entry["double_sided"] = true if c["double_sided"] == true
      entry["backimagesrc"] = c["backimagesrc"] if c["backimagesrc"].present?
      [ c["code"], entry ]
    end.sort_by(&:first)

    # One card per line so refreshes produce readable diffs.
    path = Rails.root.join("config", "card_meta.json")
    File.open(path, "w") do |f|
      f.puts "{"
      f.puts %(  "generated_at": #{Time.now.utc.iso8601.to_json},)
      f.puts %(  "source": #{uri.to_s.to_json},)
      f.puts %(  "cards": {)
      meta.each_with_index do |(code, entry), i|
        f.puts %(    #{code.to_json}: #{entry.to_json}#{i < meta.size - 1 ? ',' : ''})
      end
      f.puts "  }"
      f.puts "}"
    end
    puts "Wrote #{path} (#{meta.size} cards, #{(File.size(path) / 1024.0).round} KB)."
  end
end
