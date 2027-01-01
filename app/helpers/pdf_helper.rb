require "open-uri"
require "prawn/measurement_extensions"
require "tempfile"
require "mini_magick"
require "hexapdf"
require "get_process_mem"

# Prawn PDF origin location is at the bottom-left corner of the page (0,0)
# page still filled from top to bottom using the cursor - starts at the top
# The base unit in Prawn is the PDF Point. One PDF Point is equal to 1/72 of an inch.
# 1 inch in PDF Points: 72 pt
# 2.5 x 3.5 for standard card sizes so 180 pts x 252
# LETTER Page size 612.00 x 792.00   https://www.rubydoc.info/github/sandal/prawn/master/Prawn/Document/PageGeometry

module PdfHelper
  CARDS_PER_PAGE = 9
  CARD_WIDTH  = 180.0  # 2.5in in points — cards are drawn at this exact size
  CARD_HEIGHT = 252.0  # 3.5in in points

  # Directory for all intermediate and final PDF temp files. Using Rails' own
  # tmp/ keeps everything in one known location, easier to inspect and clean up.
  PDF_TMP_DIR = Rails.root.join("tmp", "pdf_work")

  # Max pages held in memory during a single merge pass. Larger merges are done
  # in batches of this size and merged hierarchically so peak memory stays flat
  # regardless of total page count. Tuned low to stay well under the 512MB cap.
  MERGE_BATCH_SIZE = 10

  # Default white space left between adjacent cards on every side, so an
  # imprecise cut can't slice into the neighboring card. Callers may pass
  # gap: 0 to print cards edge-to-edge instead.
  #
  # The gap trades off against the page's outer margin (see margins_for) -
  # a bigger gap shrinks the margin. HOME_GAP keeps ~4.3mm of margin, safely
  # above the ~4.2mm hardware-enforced minimum on many consumer printers.
  # PRINTSHOP_GAP drops that to ~3.35mm, which is fine for a printshop that
  # trims to size but can get clipped on a home printer.
  HOME_GAP = 2.mm
  PRINTSHOP_GAP = 3.mm
  DEFAULT_GAP = HOME_GAP
  NO_GAP = 0

  # Printshop bleed: instead of leaving PRINTSHOP_GAP as blank paper, each
  # card is drawn oversized by this many points on every side, filled by
  # mirroring the card's own edge pixels outward (see add_mirror_bleed).
  # Two neighboring cards' bleed then meets in the middle of the gap, so
  # an imprecise cut lands on continuous card art instead of blank paper -
  # 2 * BLEED == PRINTSHOP_GAP exactly, no gap remains unfilled.
  BLEED = 1.5.mm

  PAGE_WIDTH  = 612.0  # LETTER, portrait, in points
  PAGE_HEIGHT = 792.0

  # Generates a front-only PDF. `cards` is { url => quantity }.
  # Each page holds up to CARDS_PER_PAGE cards. Pages are generated one at a
  # time (one Prawn document each) and merged with pdfunite, so the in-process
  # memory footprint is bounded to a single page regardless of total card count.
  # Yields current_card index after each card is drawn for progress reporting.
  # Returns a Tempfile of the merged PDF (caller is responsible for close!).
  def self.generate(cards, page_size, gap: NO_GAP, bleed: 0, cut_marks: true, job_id: nil)
    with_processed_image_cache do
      positions = grid_positions(gap)
      total     = cards.values.sum
      current_card = 0
      page_index   = 0
      page_files   = []

      Rails.logger.info("generating PDF with #{total} cards")

      # Collect card URLs into slices of CARDS_PER_PAGE without materialising
      # the full duplicated list — iterate quantities directly.
      chunk = []
      cards.each do |url, quantity|
        quantity.times do
          chunk << url
          if chunk.size == CARDS_PER_PAGE
            page_files << render_page(job_id, page_index, gap, cut_marks: cut_marks) do |pdf|
              chunk.each_with_index do |card_url, slot|
                current_card += 1
                Rails.logger.info("Printing card #{current_card}/#{total} slot #{slot} page #{page_index + 1}")
                draw_card(pdf, card_url, positions[slot], bleed: bleed)
                yield(current_card)
              end
            end
            chunk = []
            page_index += 1
          end
        end
      end

      # Flush remaining cards that didn't fill a full page
      unless chunk.empty?
        page_files << render_page(job_id, page_index, gap, cut_marks: cut_marks) do |pdf|
          chunk.each_with_index do |card_url, slot|
            current_card += 1
            Rails.logger.info("Printing card #{current_card}/#{total} slot #{slot} page #{page_index + 1}")
            draw_card(pdf, card_url, positions[slot], bleed: bleed)
            yield(current_card)
          end
        end
      end

      combine_pages(page_files, job_id)
    end
  end

  # Generates a duplex PDF: for each group of up to CARDS_PER_PAGE cards a
  # front page is immediately followed by its back page, so a printshop can
  # duplex-print in one pass. `records` is [{ front_url:, back_url:, quantity: }].
  # `duplex_mode` controls back-page slot mirroring (see back_slot_for).
  # Same page-at-a-time memory strategy as generate — yields progress per card.
  # Returns a Tempfile of the merged PDF (caller is responsible for close!).
  def self.generate_with_backs(records, page_size, duplex_mode: "none", gap: NO_GAP, bleed: 0, cut_marks: true, job_id: nil)
    with_processed_image_cache do
      positions    = grid_positions(gap)
      total        = records.sum { |r| r[:quantity] } * 2  # front + back per card
      current_card = 0
      page_index   = 0
      page_files   = []

      Rails.logger.info("generating duplex PDF with #{total / 2} cards (#{total} images), duplex_mode=#{duplex_mode}")

      chunk = []
      records.each do |record|
        record[:quantity].times do
          chunk << record
          next unless chunk.size == CARDS_PER_PAGE

          page_files.concat(render_page_pair(chunk, positions, duplex_mode, gap, bleed, cut_marks, job_id, page_index) do |drawn|
            current_card += drawn
            yield(current_card)
          end)
          page_index += 2  # front + back count as two pages
          chunk = []
        end
      end

      # Flush remaining cards that didn't fill a full page
      unless chunk.empty?
        page_files.concat(render_page_pair(chunk, positions, duplex_mode, gap, bleed, cut_marks, job_id, page_index) do |drawn|
          current_card += drawn
          yield(current_card)
        end)
      end

      combine_pages(page_files, job_id)
    end
  end

  # ---------------------------------------------------------------------------
  # Grid helpers — unchanged
  # ---------------------------------------------------------------------------

  # 3x3 top-left corner positions for one page's cards, pitched by
  # CARD_WIDTH/HEIGHT plus the given gap (0 packs cards edge-to-edge).
  def self.grid_positions(gap)
    column_pitch = CARD_WIDTH + gap
    row_pitch    = CARD_HEIGHT + gap
    grid_height  = (3 * row_pitch) - gap
    (0...CARDS_PER_PAGE).map { |slot| [ (slot % 3) * column_pitch, grid_height - (slot / 3) * row_pitch ] }
  end

  # Margins derived from the grid+gap size so the 3×3 grid always fits fully
  # inside the page without overflow.
  def self.margins_for(gap)
    grid_width  = (3 * (CARD_WIDTH  + gap)) - gap
    grid_height = (3 * (CARD_HEIGHT + gap)) - gap
    [ (PAGE_WIDTH - grid_width) / 2, (PAGE_HEIGHT - grid_height) / 2 ]
  end

  # Maps a front grid slot (0-8, row-major) to the corresponding back slot
  # based on the duplex flip axis.
  def self.back_slot_for(front_slot, duplex_mode)
    row, col = front_slot.divmod(3)
    case duplex_mode
    when "long_edge"  then col = 2 - col
    when "short_edge" then row = 2 - row
    end
    row * 3 + col
  end

  # ---------------------------------------------------------------------------
  # Card drawing
  # ---------------------------------------------------------------------------

  # Draws a single card image into the Prawn document at the given position.
  # When `bleed` is positive (see BLEED), the card art is mirrored outward by
  # that many points on every side and drawn oversized, centered on
  # `position`, instead of at the exact CARD_WIDTH x CARD_HEIGHT box.
  #
  # The heavy work (open + crop + optional bleed + write to a PNG) is done once
  # per unique (source, bleed) pair and cached for the duration of the run, so
  # a deck with N copies of a card only processes its image once instead of N
  # times. See with_processed_image_cache.
  def self.draw_card(pdf, source, position, bleed: 0)
    path = processed_image_path(source, bleed)
    return unless path

    if bleed.positive?
      pdf.image path, width: CARD_WIDTH + (2 * bleed), height: CARD_HEIGHT + (2 * bleed),
                      at: [ position[0] - bleed, position[1] + bleed ]
    else
      pdf.image path, width: CARD_WIDTH, height: CARD_HEIGHT, at: position
    end
  end

  # Returns the filesystem path of the processed (cropped, optionally bleed-
  # extended) PNG for a card, processing and caching it on first use. Returns
  # nil if the source image can't be opened. Cached paths are reused across all
  # copies of the same card in a run and cleaned up in with_processed_image_cache.
  def self.processed_image_path(source, bleed)
    cache = processed_image_cache
    key = [ source, bleed ]
    return cache[key] if cache&.key?(key)

    # A source that already failed this run stays blank: count the extra copy
    # instead of re-downloading it for every copy.
    if (known = missing_images&.[](source))
      known[:count] += 1
      return nil
    end

    img = open_card_image(source)
    unless img
      record_missing_image(source)
      return nil
    end

    begin
      img.rotate(90) if img.width > img.height
      crop_to_card_ratio(img)
      add_mirror_bleed(img, bleed) if bleed.positive?

      # Encode the processed image as JPG (quality 90) rather than PNG. Card
      # scans are opaque photographic art with no meaningful transparency, so
      # JPG is far smaller than PNG for the same visible quality — this is the
      # image Prawn embeds and holds in memory per page, so smaller = less
      # per-page memory and smaller temp files. Dimensions are unchanged (no
      # resize/crop beyond the existing ratio crop), so there's no risk of the
      # cropping/scaling issues a resize would introduce.
      img.format("jpg")
      img.quality(90)

      # Write to a persistent temp file (not a block Tempfile) so the path stays
      # valid for reuse; tracked for cleanup at end of run.
      file = Tempfile.new([ "card", ".jpg" ], PDF_TMP_DIR)
      file.close
      img.write(file.path)

      if cache
        cache[key] = file.path
        (processed_image_files << file)
      end
      file.path
    ensure
      img&.destroy!  # free ImageMagick memory promptly
    end
  end

  # Run-scoped cache so repeated card copies aren't reprocessed. Uses a
  # thread-local (a job runs on a single thread) set up around each generate
  # call, so it never leaks between jobs or grows unbounded.
  def self.with_processed_image_cache
    FileUtils.mkdir_p(PDF_TMP_DIR)
    Thread.current[:pdf_processed_image_cache] = {}
    Thread.current[:pdf_processed_image_files] = []
    Thread.current[:pdf_missing_images] = {}
    yield
  ensure
    (Thread.current[:pdf_processed_image_files] || []).each do |f|
      f.close! rescue nil
    end
    Thread.current[:pdf_processed_image_cache] = nil
    Thread.current[:pdf_processed_image_files] = nil
  end

  def self.processed_image_cache
    Thread.current[:pdf_processed_image_cache]
  end

  def self.processed_image_files
    Thread.current[:pdf_processed_image_files]
  end
  private_class_method :processed_image_path, :with_processed_image_cache,
                       :processed_image_cache, :processed_image_files

  # Images within this fraction of the card ratio are scaled to fit exactly
  # instead of cropped. Some scans (e.g. arkham.build's 06111 Daring at 750x1085)
  # are a few percent off-ratio and already tightly framed, so cropping cuts
  # into the title bar and footer; a ~3% squash is invisible on print.
  FIT_RATIO_TOLERANCE = 0.05

  def self.crop_to_card_ratio(img)
    card_ratio = CARD_WIDTH / CARD_HEIGHT
    img_ratio  = img.width.to_f / img.height
    return if img_ratio == card_ratio

    if (img_ratio - card_ratio).abs / card_ratio <= FIT_RATIO_TOLERANCE
      # Keep the longer pixel dimension's resolution: fix width, derive height.
      target_w = img.width
      target_h = (img.width / card_ratio).round
      img.resize "#{target_w}x#{target_h}!"
      return
    end

    if img_ratio > card_ratio
      target_w = (img.height * card_ratio).round
      target_h = img.height
    else
      target_w = img.width
      target_h = (img.width / card_ratio).round
    end
    img.combine_options do |c|
      c.gravity "center"
      c.extent "#{target_w}x#{target_h}"
    end
  end

  # Extends `img`'s canvas outward by `bleed_pt` points on every side (in the
  # scale where CARD_WIDTH/CARD_HEIGHT map to the image's current pixel size),
  # filling the new border by mirroring the pixels just inside each edge
  # rather than leaving it blank. `img` must already be cropped to the card's
  # aspect ratio (crop_to_card_ratio) so pixels-per-point is the same on both
  # axes. Uses ImageMagick's mirror virtual-pixel method via a no-op distort,
  # which reflects edge pixels exactly (no blur/interpolation).
  def self.add_mirror_bleed(img, bleed_pt)
    border_x = (bleed_pt * img.width / CARD_WIDTH).round
    border_y = (bleed_pt * img.height / CARD_HEIGHT).round
    new_w = img.width + (2 * border_x)
    new_h = img.height + (2 * border_y)

    img.combine_options do |c|
      c.set "option:distort:viewport", "#{new_w}x#{new_h}-#{border_x}-#{border_y}"
      c.virtual_pixel "mirror"
      c.filter "point"
      c.distort "SRT", "0"
      c.repage.+
    end
  end

  def self.open_card_image(source)
    Thread.current[:pdf_open_error] = nil
    # Resolve remote URLs through the local disk cache to avoid redundant HTTP
    # fetches for the same card across jobs. Local asset paths (card backs) are
    # passed through unchanged — CardImageCache only handles http(s) URLs.
    resolved = source.start_with?("http") ? CardImageCache.fetch(source) : source
    unless resolved
      Thread.current[:pdf_open_error] = CardImageCache.last_error
      return nil
    end

    begin
      # MiniMagick copies the file into its own tempfile, so an overflow copy
      # (cache disk full) can be deleted as soon as it has been opened.
      MiniMagick::Image.open(resolved)
    ensure
      CardImageCache.discard_overflow(resolved)
    end
  rescue StandardError => e
    Thread.current[:pdf_open_error] = "the image file could not be read (#{e.class})"
    Rails.logger.warn("Failed to open #{source}: #{e.message}")
    nil
  end

  # Card images that could not be loaded during the most recent generate /
  # generate_with_backs run on this thread: { source => { reason:, count: } },
  # where count is how many slots were left blank. Reset at the start of every
  # run (with_processed_image_cache) and kept afterwards so the job can report
  # it; take_missing_images hands it over and clears it.
  def self.missing_images
    Thread.current[:pdf_missing_images]
  end

  def self.take_missing_images
    taken = Thread.current[:pdf_missing_images] || {}
    Thread.current[:pdf_missing_images] = nil
    taken
  end

  def self.record_missing_image(source)
    return unless missing_images

    reason = Thread.current[:pdf_open_error].presence || "the image could not be loaded"
    missing_images[source] = { reason: reason, count: 1 }
    Rails.logger.warn("Card image missing from PDF source=#{source} reason=#{reason}")
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Creates a single-page Prawn document, yields it to the caller for drawing,
  # renders it to a uniquely-named Tempfile, and returns that file.
  # The Prawn document goes out of scope immediately after render_file, so it
  # can be GC'd before the next page is started.
  def self.render_page(job_id, page_index, gap, cut_marks: true)
    left_margin, top_margin = margins_for(gap)
    pdf = Prawn::Document.new(
      page_size:    "LETTER",
      page_layout:  :portrait,
      top_margin:   top_margin,
      bottom_margin: top_margin,
      left_margin:  left_margin,
      right_margin: left_margin
    )
    yield pdf
    draw_cut_marks(pdf, gap, left_margin, top_margin) if cut_marks
    FileUtils.mkdir_p(PDF_TMP_DIR)
    tmp = Tempfile.new([ "pdf_job_#{job_id}_p#{ format('%04d', page_index) }_", ".pdf" ], PDF_TMP_DIR)
    begin
      pdf.render_file(tmp.path)
      # Drop the Prawn document reference before reclaiming so its (large)
      # object graph is collectible.
      pdf = nil
      reclaim_memory(page_index)
      Rails.logger.info("Rendered page page_index=#{page_index} file=#{File.basename(tmp.path)} size=#{File.size(tmp.path)} bytes mem=#{mem_mb}MB")
      tmp
    rescue
      tmp.close!
      raise
    end
  end
  private_class_method :render_page

  # Gap (points) left between the card grid edge and the start of a cut mark, so
  # the ticks float in the margin and never touch the card art.
  CUT_MARK_INSET = 3.0
  # Length of each cut mark tick (points).
  CUT_MARK_LENGTH = 6.0
  # Line thickness for cut marks (points).
  CUT_MARK_WIDTH = 0.5

  # Draws cut marks in the page margins indicating where to cut to separate the
  # cards. Marks are short ticks that live only in the margins, offset from the
  # grid by CUT_MARK_INSET so they never touch the card art, aligned to every
  # card edge:
  #   - Vertical cuts get a tick in the top margin and the bottom margin.
  #   - Horizontal cuts get a tick in the left margin and the right margin.
  # With no gap, adjacent cards share an edge, so there are 4 vertical + 4
  # horizontal cut positions (8 pairs of ticks). With a gap, each card is
  # bounded on both sides, giving 6 + 6.
  def self.draw_cut_marks(pdf, gap, left_margin, top_margin)
    x_edges = cut_edges(CARD_WIDTH, gap)   # relative to grid left
    y_edges = cut_edges(CARD_HEIGHT, gap)  # relative to grid bottom-up
    grid_width  = (3 * (CARD_WIDTH  + gap)) - gap
    grid_height = (3 * (CARD_HEIGHT + gap)) - gap

    # Fit inset + tick within the available margin. If the margin is tight
    # (small gap case), shrink the tick but keep at least a hair of inset.
    inset = [ CUT_MARK_INSET, left_margin - 1, top_margin - 1 ].min
    inset = 0 if inset.negative?
    tick_v = [ CUT_MARK_LENGTH, top_margin  - inset - 0.5 ].min
    tick_h = [ CUT_MARK_LENGTH, left_margin - inset - 0.5 ].min

    grid_top   = top_margin + grid_height
    grid_right = left_margin + grid_width

    # Draw in absolute page coordinates so we can reach into the margins.
    pdf.canvas do
      pdf.line_width(CUT_MARK_WIDTH)
      pdf.stroke_color("000000")

      # Vertical cut lines -> ticks in the top and bottom margins, inset from
      # the grid so they don't touch the cards.
      x_edges.each do |xe|
        px = left_margin + xe
        # below the grid
        y0 = top_margin - inset
        pdf.stroke_line([ px, y0 ], [ px, y0 - tick_v ])
        # above the grid
        y1 = grid_top + inset
        pdf.stroke_line([ px, y1 ], [ px, y1 + tick_v ])
      end

      # Horizontal cut lines -> ticks in the left and right margins, inset.
      y_edges.each do |ye|
        py = top_margin + ye
        # left of the grid
        x0 = left_margin - inset
        pdf.stroke_line([ x0, py ], [ x0 - tick_h, py ])
        # right of the grid
        x1 = grid_right + inset
        pdf.stroke_line([ x1, py ], [ x1 + tick_h, py ])
      end
    end
  end
  private_class_method :draw_cut_marks

  # Distinct cut coordinates along one axis for the 3-card grid, relative to the
  # grid's near edge. Two per card (near/far edge); shared edges dedupe when
  # gap is 0. Returns 4 values with no gap, 6 with a gap.
  def self.cut_edges(card, gap, count: 3)
    pitch = card + gap
    edges = []
    count.times do |i|
      edges << (i * pitch)
      edges << (i * pitch) + card
    end
    edges.map { |e| e.round(3) }.uniq.sort
  end
  private_class_method :cut_edges

  # Ruby's GC frees objects but does not readily return heap pages to the OS,
  # so across a long multi-page job the process RSS ratchets upward even though
  # each page is individually freed. Periodically forcing a full GC (with
  # compaction) hands memory back and defragments the heap, keeping RSS flat.
  # Running every page would be wasteful; every RECLAIM_EVERY pages is enough
  # to hold the line without a meaningful speed cost.
  RECLAIM_EVERY = 4
  def self.reclaim_memory(page_index, force: false)
    return unless force || (page_index % RECLAIM_EVERY).zero?

    GC.start(full_mark: true, immediate_sweep: true)
    GC.compact if GC.respond_to?(:compact)
  end
  private_class_method :reclaim_memory

  # Renders a front page and back page for one chunk of up to CARDS_PER_PAGE
  # records, yielding the count of images drawn for progress reporting.
  # Returns [front_tmp, back_tmp].
  def self.render_page_pair(chunk, positions, duplex_mode, gap, bleed, cut_marks, job_id, page_index)
    front_tmp = render_page(job_id, page_index, gap, cut_marks: cut_marks) do |pdf|
      chunk.each_with_index do |r, slot|
        draw_card(pdf, r[:front_url], positions[slot], bleed: bleed)
      end
    end
    yield chunk.size

    back_tmp = render_page(job_id, page_index + 1, gap, cut_marks: cut_marks) do |pdf|
      chunk.each_with_index do |r, slot|
        draw_card(pdf, r[:back_url], positions[back_slot_for(slot, duplex_mode)], bleed: bleed)
      end
    end
    yield chunk.size

    [ front_tmp, back_tmp ]
  end
  private_class_method :render_page_pair

  # Merges an ordered array of single-page Tempfiles into one PDF using
  # HexaPDF, which uses lazy loading so it does not hold every source
  # document fully in memory at once.
  #
  # Even so, the assembled document's object tree lives in memory before write,
  # so we still merge in bounded batches: each batch of MERGE_BATCH_SIZE pages
  # is merged to an intermediate file and released, then the intermediates are
  # merged the same way, recursively, until a single file remains. This keeps
  # peak memory bounded regardless of total page count.
  #
  # Cleans up all input page files. Returns a Tempfile of the merged PDF.
  def self.combine_pages(page_files, job_id)
    raise "No pages to combine" if page_files.empty?

    Rails.logger.info("Merge starting total_pages=#{page_files.size} batch_size=#{MERGE_BATCH_SIZE} mem=#{mem_mb}MB")
    result = merge_recursive(page_files, job_id, depth: 0)
    Rails.logger.info("Merge complete output=#{File.basename(result.path)} size=#{File.size(result.path)} bytes mem=#{mem_mb}MB")
    result
  end
  private_class_method :combine_pages

  # Recursively merges files in batches. Returns a single Tempfile.
  # Input files are closed/deleted as they're consumed.
  def self.merge_recursive(files, job_id, depth:)
    # Base case: one file is already the merged result
    return files.first if files.size == 1

    intermediates = []
    files.each_slice(MERGE_BATCH_SIZE).with_index do |batch, batch_index|
      # A single leftover file needs no merge — carry it forward as-is
      if batch.size == 1
        intermediates << batch.first
        next
      end
      intermediates << merge_batch(batch, job_id, depth, batch_index)
    end

    # Recurse until a single file remains
    merge_recursive(intermediates, job_id, depth: depth + 1)
  end
  private_class_method :merge_recursive

  # Merges one batch of files into a single intermediate Tempfile, loading and
  # releasing each source file one at a time. Source files are closed as
  # consumed; on error everything is cleaned up.
  def self.merge_batch(batch, job_id, depth, batch_index)
    FileUtils.mkdir_p(PDF_TMP_DIR)
    out = Tempfile.new([ "pdf_job_#{job_id}_merge_d#{depth}_b#{batch_index}_", ".pdf" ], PDF_TMP_DIR)
    begin
      target = HexaPDF::Document.new
      batch.each do |f|
        source = HexaPDF::Document.open(f.path)
        source.pages.each { |page| target.pages << target.import(page) }
        source = nil     # release the source document
        f.close!         # free the source file handle + on-disk temp as we go
      end
      # optimize: true de-duplicates shared objects, keeping the output small.
      target.write(out.path, optimize: true)
      target = nil
      reclaim_memory(0, force: true)  # full GC after each batch to hand memory back
      Rails.logger.info("Merged batch depth=#{depth} batch=#{batch_index} pages=#{batch.size} mem=#{mem_mb}MB")
      out
    rescue
      out.close!
      raise
    ensure
      # Close any source files not yet consumed (e.g. if we raised mid-batch)
      batch.each { |f| f.close! rescue nil }
    end
  end
  private_class_method :merge_batch

  # Returns current process RSS memory in MB, rounded to 1 decimal place.
  def self.mem_mb
    GetProcessMem.new.mb.round(1)
  end
  private_class_method :mem_mb

  # doesnt really work in all cases
  def self.add_black_background(image)
    region_w = (image.width * 0.05).to_i
    region_h = (image.height * 0.05).to_i
    corners  = [
      [ 0, 0 ],
      [ image.width - region_w, 0 ],
      [ 0, image.height - region_h ],
      [ image.width - region_w, image.height - region_h ]
    ]
    corners.each do |x, y|
      image.combine_options do |c|
        c.fuzz "12%"
        c.region "#{region_w}x#{region_h}+#{x}+#{y}"
        c.transparent "white"
      end
    end
    image.combine_options do |c|
      c.background "black"
      c.flatten
    end
    image.format "png" do |c|
      c.alpha "off"
    end
    image
  end
end
