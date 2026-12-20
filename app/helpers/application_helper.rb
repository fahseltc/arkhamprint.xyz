module ApplicationHelper
  CARD_IMAGE_SOURCES = {
    arkhamdb:     { name: "ArkhamDB",     url: "https://arkhamdb.com" },
    arkham_build: { name: "arkham.build", url: "https://arkham.build" }
  }.freeze

  # Name + homepage of the configured card image source (CARD_IMAGE_SOURCE).
  def card_image_source
    CARD_IMAGE_SOURCES.fetch(Rails.application.config.card_image_source, CARD_IMAGE_SOURCES[:arkhamdb])
  end

  # Link to the configured card image source, for "images come from X" copy.
  def card_image_source_link
    link_to card_image_source[:name], card_image_source[:url], target: :_blank, rel: "noopener"
  end

  def card_images_from_arkhamdb?
    Rails.application.config.card_image_source != :arkham_build
  end
end
