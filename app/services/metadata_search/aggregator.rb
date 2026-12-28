# frozen_string_literal: true

module MetadataSearch
  class Aggregator
    class << self
      def call(results, priority: [], requested_content_kind: nil, preferred_language: nil)
        new(
          results,
          priority: priority,
          requested_content_kind: requested_content_kind,
          preferred_language: preferred_language
        ).call
      end
    end

    def initialize(results, priority: [], requested_content_kind: nil, preferred_language: nil)
      @results = Array(results).compact
      @priority = Array(priority).map(&:to_s)
      @requested_content_kind = ContentKinds.normalize(requested_content_kind, default: nil)
      @preferred_language = preferred_language
    end

    def call
      @logged_disagreements = {}
      @isbn_identities = {}.compare_by_identity
      @known_isbn_identities = {}.compare_by_identity
      @result_positions = {}.compare_by_identity
      results.each_with_index { |result, index| @result_positions[result] ||= index }
      log_provider_disagreements

      clusters.map { |cluster| candidate_for(cluster) }
    end

    private

    attr_reader :results, :priority, :requested_content_kind, :preferred_language

    def log_provider_disagreements
      results.combination(2) do |left, right|
        next unless cross_provider?(left, right)

        disagreement_reasons(left, right).each do |reason|
          log_provider_disagreement(reason, left, right)
        end
      end
    end

    def cross_provider?(left, right)
      left.source.to_s != right.source.to_s
    end

    def same_normalized_title_and_author?(left, right)
      left_title = normalized_text(left.title)
      right_title = normalized_text(right.title)
      left_author = normalized_text(left.author)
      right_author = normalized_text(right.author)

      left_title.present? && left_title == right_title &&
        left_author.present? && left_author == right_author
    end

    def disagreement_reasons(left, right)
      reasons = []
      reasons << "strong_classification_mismatch" if classification_disagreement?(left, right)
      reasons << "conflicting_isbns" if isbn_disagreement?(left, right)
      reasons << "conflicting_publication_years" if publication_year_disagreement?(left, right)
      reasons
    end

    def classification_disagreement?(left, right)
      classification_conflict?(left, right) && same_identity_without_classification?(left, right)
    end

    def isbn_disagreement?(left, right)
      same_resource_kind?(left, right) &&
        same_normalized_title_and_author?(left, right) &&
        conflicting_isbn?(left, right)
    end

    def publication_year_disagreement?(left, right)
      same_resource_kind?(left, right) &&
        same_normalized_title_and_author?(left, right) &&
        left.year.present? && right.year.present? && !close_year?(left.year, right.year)
    end

    def same_identity_without_classification?(left, right)
      return false unless same_resource_kind?(left, right)
      return true if shared_isbn?(left, right)
      return false if conflicting_isbn?(left, right)

      same_normalized_title_and_author?(left, right) && close_year?(left.year, right.year)
    end

    def same_resource_kind?(left, right)
      left.resource_kind.to_s == right.resource_kind.to_s
    end

    def log_provider_disagreement(reason, left, right)
      source_pair = [ left.source.to_s, right.source.to_s ].sort
      deduplication_key = [ reason, source_pair ]
      return if @logged_disagreements[deduplication_key]

      @logged_disagreements[deduplication_key] = true
      Rails.logger.info(
        JSON.generate(
          event: "metadata_search.provider_disagreement",
          reason: reason,
          providers: [ disagreement_provider_payload(left), disagreement_provider_payload(right) ]
        )
      )
    end

    def disagreement_provider_payload(result)
      {
        source: result.source,
        source_id: result.source_id,
        content_kind: result.content_kind,
        classification_confidence: result.classification_confidence,
        isbn_10: result.isbn_10,
        isbn_13: result.isbn_13,
        year: result.year,
        resource_kind: result.resource_kind
      }.compact
    end

    def clusters
      dnb_isbn_clusters.each_with_object([]) do |cluster, groups|
        group = groups.find { |members| clusters_match?(members, cluster) && clusters_compatible?(members, cluster) }
        group ? group.concat(cluster) : groups << cluster
      end
    end

    def dnb_isbn_clusters
      results.each_with_object([]) do |result, groups|
        group = groups.find do |members|
          members.any? { |member| dnb_shared_isbn_match?(member, result) } && compatible_member?(members, result)
        end
        group ? group << result : groups << [ result ]
      end
    end

    def dnb_shared_isbn_match?(left, right)
      dnb_pair?(left, right) && same_resource_kind?(left, right) &&
        !classification_conflict?(left, right) && shared_isbn?(left, right)
    end

    def compatible_member?(members, result)
      members.none? { |member| classification_conflict?(member, result) || conflicting_isbn?(member, result) }
    end

    def clusters_match?(left_group, right_group)
      left_group.any? { |left| right_group.any? { |right| match?(left, right) } }
    end

    def clusters_compatible?(left_group, right_group)
      left_group.all? { |left| compatible_member?(right_group, left) }
    end

    def match?(left, right)
      return false if left.resource_kind.to_s != right.resource_kind.to_s
      return false if classification_conflict?(left, right)
      return true if shared_isbn?(left, right)
      return false if conflicting_isbn?(left, right)
      return false unless same_normalized_title_and_author?(left, right)

      close_year?(left.year, right.year)
    end

    def shared_isbn?(left, right)
      return isbn_identities(left).intersect?(isbn_identities(right)) unless dnb_pair?(left, right)

      known_isbn_identities(left).intersect?(known_isbn_identities(right))
    end

    def dnb_pair?(left, right)
      [ left, right ].any? { |result| result.source.to_s == "dnb" }
    end

    def conflicting_isbn?(left, right)
      left_isbns = isbn_identities(left)
      right_isbns = isbn_identities(right)
      left_isbns.any? && right_isbns.any? && (left_isbns & right_isbns).empty?
    end

    def isbns(result)
      [ result.isbn_10, result.isbn_13 ].compact.map { |isbn| isbn.to_s.delete(" -") }.reject(&:blank?)
    end

    def isbn_identities(result)
      @isbn_identities[result] ||= normalized_isbns(isbns(result))
    end

    def known_isbn_identities(result)
      @known_isbn_identities[result] ||= isbn_identities(result) | normalized_isbns(result.isbns)
    end

    def normalized_isbns(values)
      values.map do |isbn|
        identifier = isbn.to_s.delete(" -").upcase
        next identifier unless identifier.match?(/\A\d{9}[\dX]\z/)

        digits = identifier.chars.map { |digit| digit == "X" ? 10 : digit.to_i }
        next identifier unless digits.each_with_index.sum { |digit, index| digit * (10 - index) } % 11 == 0

        # Compare valid ISBN-10s using their ISBN-13 equivalent, while keeping
        # the provider's original identifiers in the returned candidate.
        body = "978#{identifier[0, 9]}"
        checksum = body.chars.each_with_index.sum { |digit, index| digit.to_i * (index.even? ? 1 : 3) }
        "#{body}#{(10 - checksum % 10) % 10}"
      end
    end

    def normalized_text(value)
      value.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish
    end

    def close_year?(left_year, right_year)
      return true if left_year.blank? || right_year.blank?

      (left_year.to_i - right_year.to_i).abs <= 1
    end

    def classification_conflict?(left, right)
      return false if left.content_kind == right.content_kind

      strong_classification?(left) && strong_classification?(right)
    end

    def strong_classification?(result)
      result.classification_confidence.to_i >= ContentClassifier::STRONG_CONFIDENCE
    end

    def candidate_for(group)
      ordered = group.sort_by { |result| [ language_rank(result), provider_rank(result.source), @result_positions[result] ] }
      primary = ordered.first
      classification = classification_for(ordered)

      Candidate.new(
        canonical_key: canonical_key_for(group, primary),
        title: first_present(ordered, :title),
        author: first_present(ordered, :author),
        year: first_present(ordered, :year),
        description: first_present(ordered, :description),
        cover_url: first_present(ordered, :cover_url),
        series_name: first_present(ordered, :series_name),
        series_position: first_present(ordered, :series_position),
        has_ebook: any_truthy?(group, :has_ebook),
        has_audiobook: any_truthy?(group, :has_audiobook),
        sources: ordered.map { |result| source_entry(result) },
        editions: edition_entries(group, primary),
        confidence: confidence_for(group),
        content_kind: classification[:content_kind],
        resource_kind: first_present(ordered, :resource_kind) || "work",
        classification_evidence: classification[:evidence],
        classification_confidence: classification[:confidence],
        categories: group.flat_map(&:categories).compact_blank.uniq,
        subjects: group.flat_map(&:subjects).compact_blank.uniq,
        collection_source: first_present(ordered, :collection_source),
        collection_id: first_present(ordered, :collection_id),
        collection_title: first_present(ordered, :collection_title),
        issue_number: first_present(ordered, :issue_number),
        release_date: first_present(ordered, :release_date),
        language: first_present(ordered, :language),
        source_rank: @result_positions[primary]
      )
    end

    def canonical_key_for(group, primary)
      isbn = group.flat_map { |result| isbns(result) }.first
      return "isbn:#{isbn}" if isbn.present?

      primary.work_id
    end

    def first_present(group, field)
      group.map { |result| result.public_send(field) }.find(&:present?)
    end

    def any_truthy?(group, field)
      return true if group.any? { |result| result.public_send(field) == true }
      return false if group.any? { |result| result.public_send(field) == false }

      nil
    end

    def classification_for(ordered)
      strongest = ordered.max_by { |result| result.classification_confidence.to_i }
      confidence = strongest.classification_confidence.to_i
      requested_fallback = requested_content_kind && confidence < ContentClassifier::STRONG_CONFIDENCE
      content_kind = if requested_fallback
        requested_content_kind
      else
        strongest.content_kind
      end
      evidence = ordered.flat_map(&:classification_evidence).compact_blank.uniq
      evidence << "requested_kind:#{requested_content_kind}" if requested_fallback

      {
        content_kind: ContentKinds.normalize(content_kind),
        confidence: confidence,
        evidence: evidence.uniq
      }
    end

    def source_entry(result)
      {
        source: result.source,
        source_id: result.source_id,
        source_name: result.source_name,
        source_url: result.source_url,
        work_id: result.work_id
      }
    end

    def edition_entries(group, primary)
      group.reject { |result| result == primary }.map do |result|
        {
          source: result.source,
          source_id: result.source_id,
          isbn_10: result.isbn_10,
          isbn_13: result.isbn_13,
          publisher: result.publisher,
          year: result.year,
          page_count: result.page_count,
          resource_kind: result.resource_kind
        }.compact
      end
    end

    def confidence_for(group)
      return 100 if group.size > 1 && group.any? { |result| isbns(result).any? }
      return 90 if group.size > 1

      70
    end

    def language_rank(result)
      preferred_language && result.language != preferred_language ? 1 : 0
    end

    def provider_rank(source)
      priority.index(source.to_s) || priority.size
    end
  end
end
