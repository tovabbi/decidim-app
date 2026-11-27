# frozen_string_literal: true

require "set"

module CloneOrg
  # Pure-Ruby text rewriting used by script/clone_organization.rb. It has no
  # Rails dependency, so it can be tested with `ruby --disable-gems`.
  #
  # It rewrites, inside any string (also inside nested JSON hashes/arrays):
  #   * the old host name -> the new host name
  #   * "Verőce" (all case forms, with Hungarian suffixes) -> "Dunaminta"
  #   * Decidim GlobalIDs (gid://app/Decidim::Foo/12) -> the id in the copy
  #   * mentions of users (@nick, /profiles/nick) and full real names
  #   * internal links such as /f/12 and /proposals/34 -> ids in the copy
  class Rewriter
    TOWN_FROM = /ver[őo]c(?:é(ben|ből|be|ről|re|től|hez|vel|nek|nél|vé|ért|ig|n|t)|[eé])?/i
    HARMONY = {
      "ben" => "ban", "ből" => "ból", "be" => "ba", "ről" => "ról", "re" => "ra",
      "től" => "tól", "hez" => "hoz", "vel" => "val", "nek" => "nak", "nél" => "nál",
      "vé" => "vá", "ért" => "ért", "ig" => "ig", "n" => "n", "t" => "t"
    }.freeze
    GID = %r{gid://([\w\-.]+)/([\w:]+)/(\d+)}
    COMPONENT_LINK = %r{(/f/)(\d+)}
    RESOURCE_LINK = %r{(?<=/)(proposals|meetings|debates|results|projects|posts|budgets|sortitions|collaborative_drafts)/(\d+)}
    RESOURCE_TABLES = {
      "proposals" => "decidim_proposals_proposals",
      "meetings" => "decidim_meetings_meetings",
      "debates" => "decidim_debates_debates",
      "results" => "decidim_accountability_results",
      "projects" => "decidim_budgets_projects",
      "posts" => "decidim_blogs_posts",
      "budgets" => "decidim_budgets_budgets",
      "sortitions" => "decidim_sortitions_sortitions",
      "collaborative_drafts" => "decidim_proposals_collaborative_drafts"
    }.freeze

    attr_reader :counts

    # old_host/new_host: host names
    # new_town: replacement for the town name (default "Dunaminta")
    # table_for_class: ->(class_name) { table name or nil }
    # map_id: ->(table, old_id) { new id, or nil when the row is not copied }
    # nick_map / name_map: old nickname => new nickname, old name => new name
    def initialize(old_host:, new_host:, table_for_class:, map_id:, new_town: "Dunaminta", nick_map: {}, name_map: {})
      @old_host_re = /#{Regexp.escape(old_host)}/i
      @new_host = new_host
      @new_town = new_town
      @table_for_class = table_for_class
      @map_id = map_id
      @nick_map = nick_map.transform_keys(&:downcase)
      @nick_re = build_nick_regex(@nick_map.keys)
      @name_map = name_map
      @name_re = build_name_regex(name_map.keys)
      @counts = Hash.new(0)
    end

    def town(str)
      str.gsub(TOWN_FROM) do
        match = Regexp.last_match
        src = match[0]
        base =
          if match[1]
            "#{@new_town.downcase[0..-2]}á#{HARMONY[match[1].downcase]}"
          elsif src =~ /[éÉ]\z/
            "#{@new_town.downcase[0..-2]}á"
          else
            @new_town.downcase
          end
        @counts[:town] += 1
        apply_case(src, base)
      end
    end

    def rewrite_string(str)
      return str if str.nil? || str.empty?

      out = str
      if out.match?(@old_host_re)
        out = out.gsub(@old_host_re) do
          @counts[:host] += 1
          @new_host
        end
      end
      out = town(out) if out.match?(TOWN_FROM)
      out = rewrite_gids(out) if out.include?("gid://")
      out = rewrite_users(out)
      out = rewrite_links(out) if out.include?("/f/") || out.match?(RESOURCE_LINK)
      out
    end

    def rewrite_value(value)
      case value
      when String then rewrite_string(value)
      when Array then value.map { |v| rewrite_value(v) }
      when Hash then value.transform_values { |v| rewrite_value(v) }
      else value
      end
    end

    private

    def apply_case(src, replacement)
      letters = src.scan(/\p{L}/)
      if letters.size > 2 && letters.all? { |c| c == c.upcase }
        replacement.upcase
      elsif src[0] == src[0].upcase
        replacement[0].upcase + replacement[1..]
      else
        replacement
      end
    end

    def rewrite_gids(str)
      str.gsub(GID) do
        whole, app, klass, id = Regexp.last_match.to_a
        table = @table_for_class.call(klass)
        new_id = table && @map_id.call(table, id.to_i)
        if new_id
          @counts[:gid] += 1
          "gid://#{app}/#{klass}/#{new_id}"
        else
          whole
        end
      end
    end

    def rewrite_users(str)
      out = str
      if @nick_re
        out = out.gsub(@nick_re) do
          @counts[:nickname] += 1
          "#{Regexp.last_match(1)}#{@nick_map[Regexp.last_match(2).downcase]}"
        end
      end
      if @name_re
        out = out.gsub(@name_re) do
          @counts[:name] += 1
          @name_map[Regexp.last_match(0)]
        end
      end
      out
    end

    def rewrite_links(str)
      out = str.gsub(COMPONENT_LINK) do
        _whole, prefix, id = Regexp.last_match.to_a
        new_id = @map_id.call("decidim_components", id.to_i)
        @counts[:link] += 1 if new_id
        "#{prefix}#{new_id || id}"
      end
      out.gsub(RESOURCE_LINK) do
        _whole, kind, id = Regexp.last_match.to_a
        new_id = @map_id.call(RESOURCE_TABLES.fetch(kind), id.to_i)
        @counts[:link] += 1 if new_id
        "#{kind}/#{new_id || id}"
      end
    end

    # Matches "@nick", "/profiles/nick" and data-id="nick" (editor mentions).
    def build_nick_regex(nicks)
      return nil if nicks.empty?

      alt = nicks.sort_by { |n| -n.length }.map { |n| Regexp.escape(n) }.join("|")
      %r{((?<![\w\-.])@|/profiles/|data-id=")(#{alt})(?![\w\-])}i
    end

    def build_name_regex(names)
      names = names.select { |n| n.to_s.strip.include?(" ") && n.length >= 5 }
      return nil if names.empty?

      alt = names.sort_by { |n| -n.length }.map { |n| Regexp.escape(n) }.join("|")
      /(?<![[:alpha:]])(?:#{alt})/
    end
  end
end
