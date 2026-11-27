# frozen_string_literal: true

# Copies a whole Decidim organization (all data) into a new organization of the
# same database, replacing the town name and anonymizing the users.
#
# Run it inside the web container (see docs/clone_organization.md):
#
#   NEW_HOST=dunaminta.kanyarulat.hu bin/rails runner script/clone_organization.rb          # dry run
#   APPLY=1 NEW_HOST=dunaminta.kanyarulat.hu bin/rails runner script/clone_organization.rb  # real run
#
# Environment variables
#   NEW_HOST          required. Host name of the new organization.
#   SOURCE_ORG_ID     organization to copy (default 2).
#   NEW_NAME          organization name in the copy (default: the old name with the town replaced).
#   APPLY=1           really write. Without it everything runs in a transaction that is rolled back.
#   ADMIN_EMAIL       real e-mail address for the first admin of the copy (so you can log in / reset the password).
#   PASSWORD          password of all copied users (default: generated and printed at the end).
#   DUMMY_EMAIL_DOMAIN  domain for the dummy e-mail addresses (default example.invalid).
#   SKIP_TABLES       extra tables not to copy, comma separated.
#   ALLOW_UNRESOLVED=1  go on although some *_id columns could not be matched to a table.
#   ID_OFFSET         copied rows get id + ID_OFFSET (default 1000000).
#
# How it works: every copied row keeps its old id + ID_OFFSET, so references between
# rows only need the same shift. Which rows belong to the organization is found by
# following the references (belongs_to associations, foreign keys, polymorphic
# *_type/*_id pairs) starting from the organization row.
require "set"
require "yaml"
require "securerandom"
require_relative "clone_org/rewriter"

abort "NEW_HOST is required (e.g. NEW_HOST=dunaminta.kanyarulat.hu)" if ENV["NEW_HOST"].to_s.strip.empty?

SOURCE_ID = Integer(ENV.fetch("SOURCE_ORG_ID", "2"))
NEW_HOST = ENV.fetch("NEW_HOST").strip.downcase
APPLY = ENV["APPLY"] == "1"
OFFSET = Integer(ENV.fetch("ID_OFFSET", "1000000"))
DUMMY_DOMAIN = ENV.fetch("DUMMY_EMAIL_DOMAIN", "example.invalid")
ORG_TABLE = "decidim_organizations"
USERS_TABLE = "decidim_users"
BLOBS = "active_storage_blobs"
ATTACHMENTS = "active_storage_attachments"

# Never copied: bookkeeping, history, private messages, notifications, logins,
# tokens and job queues.
SKIP_TABLES = (%w(
  schema_migrations ar_internal_metadata versions
  active_storage_variant_records active_storage_blobs active_storage_attachments
  decidim_action_logs decidim_notifications
  decidim_identities decidim_authorizations decidim_authorization_transfers
  decidim_messaging_conversations decidim_messaging_messages
  decidim_messaging_participations decidim_messaging_receipts
  decidim_share_tokens decidim_reminders decidim_reminder_records decidim_reminder_deliveries
  decidim_system_admins decidim_user_suspensions
  oauth_access_grants oauth_access_tokens oauth_applications decidim_oauth_applications
  decidim_open_data_exports delayed_jobs good_jobs
) + ENV.fetch("SKIP_TABLES", "").split(",").map(&:strip)).to_set.freeze

# Columns holding integers called *_id that are NOT references to a copied row.
NOT_REFERENCES = %w(external_id uid).to_set.freeze
# "table.column" => table it points to, where the name does not reveal it.
REF_OVERRIDES = {
  "decidim_users.block_id" => "decidim_user_blocks",
  "decidim_metrics.decidim_taxonomy_id" => "decidim_taxonomies",
  "decidim_assembly_members.decidim_assembly_id" => "decidim_assemblies"
}.freeze
# Handled by hand in the transform step (target depends on another column).
HANDLED = %w(decidim_content_blocks.scoped_resource_id).to_set.freeze
# Legacy columns whose target table no longer exists: copied as NULL.
NULL_COLUMNS = %w(decidim_metrics.decidim_category_id).to_set.freeze
TEXT_TYPES = %i(string text json jsonb).freeze
NO_REWRITE = /(\A(type|key|encrypted_password|checksum|content_type|filename|locale|omniauth_settings|smtp_settings)\z)|(_type\z)|(token)/.freeze

conn = ActiveRecord::Base.respond_to?(:lease_connection) ? ActiveRecord::Base.lease_connection : ActiveRecord::Base.connection
abort "This script needs PostgreSQL" unless conn.adapter_name =~ /postg/i

def say(msg = "")
  puts msg
  $stdout.flush
end

def ascii(str)
  str.tr("áéíóöőúüűÁÉÍÓÖŐÚÜŰ", "aeiooouuuAEIOOOUUU").downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "")
end

say "== Clone organization #{SOURCE_ID} -> #{NEW_HOST} (#{APPLY ? 'APPLY' : 'DRY RUN'}) =="

# ------------------------------------------------------------------ checks
is_super = conn.select_value("SELECT rolsuper FROM pg_roles WHERE rolname = current_user")
unless is_super == true || is_super == "t"
  abort "The database user is not a superuser, so foreign key checks can not be switched off while copying. Aborting."
end
source_org = Decidim::Organization.find_by(id: SOURCE_ID) || abort("Organization #{SOURCE_ID} not found")
abort "Host #{NEW_HOST} already belongs to an organization" if Decidim::Organization.exists?(host: NEW_HOST)
old_host = source_org.host
say "Source: #{source_org.id} #{old_host} (#{source_org.name})"

# ------------------------------------------------------------------ schema map
Rails.application.eager_load!
all_tables = conn.tables - ["schema_migrations"]
copy_candidates = all_tables.reject { |t| SKIP_TABLES.include?(t) }

# belongs_to associations: table => { fk column => target table }
refs = Hash.new { |h, k| h[k] = {} }
ActiveRecord::Base.descendants.each do |model|
  next if model.abstract_class? || model.name.to_s.start_with?("ActiveStorage", "ActionText", "ActiveRecord::")

  table = model.table_name
  next unless all_tables.include?(table)

  model.reflect_on_all_associations(:belongs_to).each do |reflection|
    next if reflection.polymorphic?

    fk = reflection.foreign_key
    next if fk.is_a?(Array)

    target = begin
      reflection.klass.table_name
    rescue StandardError
      nil
    end
    refs[table][fk.to_s] ||= target if target && all_tables.include?(target)
  end
rescue StandardError => e
  say "  (skipped model #{model.name}: #{e.class})"
end

all_tables.each do |table|
  conn.foreign_keys(table).each do |fk|
    next unless fk.column.is_a?(String)

    refs[table][fk.column] ||= fk.to_table
  end
end

class_to_table_cache = {}
class_to_table = lambda do |class_name|
  class_to_table_cache.fetch(class_name) do
    klass = class_name.safe_constantize
    table = klass.respond_to?(:table_name) && klass.respond_to?(:abstract_class?) && !klass.abstract_class? ? klass.table_name : nil
    class_to_table_cache[class_name] = table
  end
end

meta = {}   # table => { cols:, pk:, ref: {col=>table}, poly: {col=>type_col}, text: [cols], tokens: [cols] }
unresolved = []
no_pk = []
copy_candidates.each do |table|
  columns = conn.columns(table).reject { |c| c.respond_to?(:virtual?) && c.virtual? }
  names = columns.map(&:name)
  pk = conn.primary_key(table)
  pk_column = columns.find { |c| c.name == pk }
  unless pk == "id" && pk_column && %i(integer bigint).include?(pk_column.type)
    no_pk << table
    next
  end
  info = { columns: columns, ref: {}, poly: {}, text: [], tokens: [], nulls: [] }
  columns.each do |col|
    name = col.name
    key = "#{table}.#{name}"
    if %i(integer bigint).include?(col.type) && name.end_with?("_id") && name != "id" && !NOT_REFERENCES.include?(name) && !HANDLED.include?(key)
      type_col = name.sub(/_id\z/, "_type")
      if names.include?(type_col)
        info[:poly][name] = type_col
      elsif REF_OVERRIDES[key]
        info[:ref][name] = REF_OVERRIDES[key]
      elsif refs[table][name]
        info[:ref][name] = refs[table][name]
      elsif name == "parent_id"
        info[:ref][name] = table
      else
        stem = name.sub(/_id\z/, "").sub(/\Adecidim_/, "")
        plural = stem.pluralize
        found = all_tables.select { |t| [stem, plural].any? { |s| t == "decidim_#{s}" || t.end_with?("_#{s}") } }
        if found.size == 1
          info[:ref][name] = found.first
        elsif NULL_COLUMNS.include?(key)
          info[:nulls] << name
        else
          unresolved << key
        end
      end
    end
    info[:text] << name if TEXT_TYPES.include?(col.type) && name !~ NO_REWRITE
  end
  # Columns with their own unique index (tokens, uuids, identifiers) must get fresh values.
  conn.indexes(table).each do |index|
    next unless index.unique && index.columns.is_a?(Array) && index.columns.size == 1 && index.where.nil?

    col = index.columns.first
    column = columns.find { |c| c.name == col }
    next if table == ORG_TABLE || col == "id" || column.nil? || info[:ref].key?(col) || info[:poly].key?(col)
    next unless %i(string text uuid).include?(column.type)

    info[:tokens] << col
  end
  meta[table] = info
end
say "Tables considered: #{meta.size}. Tables without integer id (not copied): #{no_pk.join(', ').presence || 'none'}"
regenerated = meta.flat_map { |t, i| i[:tokens].map { |c| "#{t}.#{c}" } }
say "Unique columns that get new values in the copy: #{regenerated.join(', ').presence || 'none'}"
unless unresolved.empty?
  say "!! Columns ending in _id that could not be matched to a table (copied unchanged):"
  unresolved.each { |u| say "   #{u}" }
  abort "Add them to NOT_REFERENCES or fix the mapping, or set ALLOW_UNRESOLVED=1" if APPLY && ENV["ALLOW_UNRESOLVED"] != "1"
end

# ------------------------------------------------------------------ find the rows that belong to the org
say "Finding rows that belong to organization #{SOURCE_ID} ..."
in_scope = Hash.new { |h, k| h[k] = Set.new }
in_scope[ORG_TABLE] << SOURCE_ID
scan = {} # table => [[id, {col=>value}], ...]
meta.each do |table, info|
  cols = info[:ref].keys + info[:poly].keys + info[:poly].values
  select_cols = (["id"] + cols).uniq.map { |c| conn.quote_column_name(c) }.join(", ")
  names = (["id"] + cols).uniq
  values = conn.select_all("SELECT #{select_cols} FROM #{conn.quote_table_name(table)}").cast_values
  values = values.map { |v| [v] } if names.size == 1 # cast_values returns a flat list for one column
  scan[table] = values.map { |row| [row[0], names.zip(row).to_h] }
end

point_in_scope = lambda do |table, id|
  table && id && in_scope[table].include?(id)
end

loop do
  changed = false
  scan.each do |table, rows|
    info = meta[table]
    rows.each do |id, values|
      next if in_scope[table].include?(id)

      hit = info[:ref].any? { |col, target| point_in_scope.call(target, values[col]) } ||
            info[:poly].any? { |col, type_col| point_in_scope.call(class_to_table.call(values[type_col].to_s), values[col]) }
      next unless hit

      in_scope[table] << id
      changed = true
    end
  end
  break unless changed
end
scan = nil
cloned_tables = in_scope.keys.select { |t| t == ORG_TABLE || (meta[t] && in_scope[t].any?) }.sort
too_big = cloned_tables.select { |t| in_scope[t].max.to_i >= OFFSET }
abort "Ids are too large for ID_OFFSET=#{OFFSET} in: #{too_big.join(', ')}" if too_big.any?

say "Tables with rows to copy:"
cloned_tables.each { |t| say format("   %-60s %7d", t, in_scope[t].size) }
say "Tables in the database that are skipped or empty for this org: " \
    "#{(all_tables - cloned_tables - ['active_storage_blobs']).sort.join(', ')}"

# ------------------------------------------------------------------ users: new names
names_cfg = YAML.load_file(File.join(__dir__, "clone_org", "names.yml"))
rng = Random.new(20_260_101)
used_nicks = Set.new
user_rows = conn.select_all(
  "SELECT id, type, name, nickname, admin, deleted_at, managed FROM #{USERS_TABLE} WHERE id IN (#{in_scope[USERS_TABLE].to_a.sort.join(',').presence || 'NULL'}) ORDER BY id"
).to_a
user_plan = {}
nick_map = {}
name_map = {}
group_index = 0
admin_assigned = false
user_rows.each do |row|
  next if row["deleted_at"]

  group = row["type"] == "Decidim::UserGroup"
  if group
    base = names_cfg["groups"][group_index % names_cfg["groups"].size]
    name = group_index >= names_cfg["groups"].size ? "#{base} #{group_index / names_cfg['groups'].size + 1}" : base
    group_index += 1
    nick_base = ascii(name)
  else
    female = rng.rand < 0.5
    surname = names_cfg["surnames"].sample(random: rng)
    given = (female ? names_cfg["female_names"] : names_cfg["male_names"]).sample(random: rng)
    name = "#{surname} #{given}"
    nick_base = ascii(name)
  end
  nick = nick_base[0, 20]
  counter = 1
  while used_nicks.include?(nick)
    counter += 1
    nick = "#{nick_base[0, 20 - counter.to_s.size]}#{counter}"
  end
  used_nicks << nick
  email = "#{nick}@#{DUMMY_DOMAIN}"
  if row["admin"] && !admin_assigned && ENV["ADMIN_EMAIL"].to_s.strip != ""
    email = ENV["ADMIN_EMAIL"].strip
    admin_assigned = true
  end
  user_plan[row["id"]] = { name: name, nickname: nick, email: email, group: group, admin: row["admin"] }
  nick_map[row["nickname"]] = nick if row["nickname"].to_s != ""
  name_map[row["name"]] = name if row["name"].to_s.include?(" ")
end
say "Users to anonymize: #{user_plan.size} (groups: #{user_plan.values.count { |u| u[:group] }}). Examples:"
user_plan.values.first(8).each { |u| say "   #{u[:name]}  /  #{u[:nickname]}  /  #{u[:email]}#{u[:admin] ? '  [admin]' : ''}" }

password = ENV["PASSWORD"].presence || "Dunaminta-#{SecureRandom.alphanumeric(8)}"
password_digest = Decidim::User.new.tap { |u| u.password = password }.encrypted_password

# ------------------------------------------------------------------ id mapping + text rewriting
new_org_id = conn.select_value("SELECT nextval(pg_get_serial_sequence('#{ORG_TABLE}', 'id'))").to_i
stats = Hash.new(0)
map_id = lambda do |table, id|
  return nil if id.nil?
  return new_org_id if table == ORG_TABLE && id == SOURCE_ID

  in_scope[table].include?(id) ? id + OFFSET : nil
end
rewriter = CloneOrg::Rewriter.new(
  old_host: old_host, new_host: NEW_HOST, table_for_class: class_to_table, map_id: map_id,
  nick_map: nick_map, name_map: name_map
)
json_id_keys = Hash.new { |h, k| h[k] = Set.new }
scan_json = lambda do |where, value|
  case value
  when Hash
    value.each do |k, v|
      json_id_keys[where] << k if k.to_s =~ /_id\z/ && (v.is_a?(Integer) || v.is_a?(Array))
      scan_json.call(where, v)
    end
  when Array then value.each { |v| scan_json.call(where, v) }
  end
end

blob_jobs = []
step_table = "decidim_participatory_process_steps"

transform = lambda do |table, attrs|
  info = meta[table]
  old_id = attrs["id"]
  attrs["id"] = table == ORG_TABLE ? new_org_id : old_id + OFFSET

  info[:ref].each do |col, target|
    value = attrs[col]
    next if value.nil?

    mapped = map_id.call(target, value)
    if mapped
      attrs[col] = mapped
    elsif SKIP_TABLES.include?(target)
      attrs[col] = nil
      stats["#{table}.#{col} -> #{target} (skipped table): set to NULL"] += 1
    else
      stats["#{table}.#{col} -> #{target}: row not in copy, value kept"] += 1
    end
  end
  info[:poly].each do |col, type_col|
    value = attrs[col]
    next if value.nil?

    target = class_to_table.call(attrs[type_col].to_s)
    mapped = target && map_id.call(target, value)
    if mapped
      attrs[col] = mapped
    elsif target && SKIP_TABLES.include?(target)
      stats["#{table}.#{col} -> #{target} (skipped table): value kept"] += 1
    elsif target.nil? || in_scope[target].any?
      stats["#{table}.#{col} (#{attrs[type_col]}): row not in copy, value kept"] += 1
    end
  end

  info[:text].each do |col|
    value = attrs[col]
    next if value.nil?

    scan_json.call("#{table}.#{col}", value) if value.is_a?(Hash) || value.is_a?(Array)
    attrs[col] = rewriter.rewrite_value(value)
  end
  info[:tokens].each do |col|
    column = info[:columns].find { |c| c.name == col }
    attrs[col] =
      if column.type == :uuid then SecureRandom.uuid
      elsif column.null then nil
      else SecureRandom.hex(10)
      end
  end
  info[:nulls].each { |col| attrs[col] = nil }

  case table
  when "decidim_short_links"
    params = attrs["params"]
    if params.is_a?(Hash) && params["meeting_id"].is_a?(Integer)
      params = params.merge("meeting_id" => map_id.call("decidim_meetings_meetings", params["meeting_id"]) || params["meeting_id"])
      attrs["params"] = params
    end
  when "decidim_content_blocks"
    if attrs["scoped_resource_id"]
      target =
        case attrs["scope_name"].to_s
        when /newsletter/ then "decidim_newsletters"
        when /process_group/ then "decidim_participatory_process_groups"
        when /assembly/ then "decidim_assemblies"
        when /process/ then "decidim_participatory_processes"
        when /static_page/ then "decidim_static_pages"
        end
      mapped = target && map_id.call(target, attrs["scoped_resource_id"])
      if mapped
        attrs["scoped_resource_id"] = mapped
      else
        stats["decidim_content_blocks.scoped_resource_id (scope #{attrs['scope_name']}): not mapped, value kept"] += 1
      end
    end
  when "decidim_components"
    if attrs["step_settings"].is_a?(Hash)
      attrs["step_settings"] = attrs["step_settings"].transform_keys do |key|
        key.to_s =~ /\A\d+\z/ ? (map_id.call(step_table, key.to_i) || key).to_s : key
      end
    end
  when ORG_TABLE
    attrs["host"] = NEW_HOST
    attrs["secondary_hosts"] = [] if attrs.key?("secondary_hosts")
    attrs["name"] = ENV["NEW_NAME"] if ENV["NEW_NAME"].to_s != "" && attrs.key?("name")
    if attrs["smtp_settings"].is_a?(Hash) && attrs["smtp_settings"]["from_label"].is_a?(String)
      attrs["smtp_settings"] = attrs["smtp_settings"].merge("from_label" => rewriter.rewrite_string(attrs["smtp_settings"]["from_label"]))
    end
  when USERS_TABLE
    plan = user_plan[old_id]
    if plan
      attrs["name"] = plan[:name]
      attrs["nickname"] = plan[:nickname]
      attrs["email"] = plan[:email]
      attrs["personal_url"] = nil if attrs.key?("personal_url")
      attrs["about"] = nil if attrs.key?("about")
      attrs["extended_data"] = {} if attrs.key?("extended_data")
      attrs["encrypted_password"] = password_digest
      attrs["unconfirmed_email"] = nil if attrs.key?("unconfirmed_email")
    end
    %w(current_sign_in_ip last_sign_in_ip).each { |c| attrs[c] = nil if attrs.key?(c) }
    attrs["email_on_notification"] = false if attrs.key?("email_on_notification")
    attrs["notifications_sending_frequency"] = "none" if attrs.key?("notifications_sending_frequency")
    attrs["newsletter_notifications_at"] = nil if attrs.key?("newsletter_notifications_at")
  end
  attrs
end

# ------------------------------------------------------------------ copy
anonymous_models = {}
model_for = lambda do |table|
  anonymous_models[table] ||= Class.new(ActiveRecord::Base) do
    self.table_name = table
    self.inheritance_column = nil
    def self.name = "CloneRow"
  end
end

report = []
ActiveRecord::Base.transaction do
  conn.execute("SET LOCAL session_replication_role = 'replica'")

  cloned_tables.each do |table|
    model = model_for.call(table)
    virtual = model.column_names - meta[table][:columns].map(&:name)
    copied = 0
    in_scope[table].to_a.sort.each_slice(500) do |ids|
      rows = model.where(id: ids).map do |record|
        attrs = record.attributes
        virtual.each { |v| attrs.delete(v) }
        transform.call(table, attrs)
      end
      model.insert_all!(rows, record_timestamps: false) unless rows.empty?
      copied += rows.size
    end
    report << [table, in_scope[table].size, copied]
  end

  # ---- files (ActiveStorage): attachments of copied records (not user avatars)
  attachment_rows = ActiveStorage::Attachment.order(:id).map(&:attributes)
  wanted = attachment_rows.select do |row|
    table = class_to_table.call(row["record_type"].to_s)
    table && table != USERS_TABLE && in_scope[table].include?(row["record_id"])
  end
  blob_ids = wanted.map { |r| r["blob_id"] }.uniq
  blobs = ActiveStorage::Blob.where(id: blob_ids).index_by(&:id)
  new_blobs = []
  wanted.map { |r| r["blob_id"] }.uniq.each do |blob_id|
    blob = blobs[blob_id]
    next unless blob

    attrs = blob.attributes
    new_key = ActiveStorage::Blob.generate_unique_secure_token
    blob_jobs << [blob, new_key]
    attrs["id"] = blob.id + OFFSET
    attrs["key"] = new_key
    new_blobs << attrs
  end
  ActiveStorage::Blob.insert_all!(new_blobs, record_timestamps: false) unless new_blobs.empty?
  new_attachments = wanted.filter_map do |row|
    next unless blobs[row["blob_id"]]

    table = class_to_table.call(row["record_type"].to_s)
    row.merge("id" => row["id"] + OFFSET, "blob_id" => row["blob_id"] + OFFSET, "record_id" => map_id.call(table, row["record_id"]))
  end
  ActiveStorage::Attachment.insert_all!(new_attachments, record_timestamps: false) unless new_attachments.empty?
  report << [ATTACHMENTS, wanted.size, new_attachments.size]
  report << [BLOBS, blob_ids.size, new_blobs.size]

  # ---- sequences
  (cloned_tables - [ORG_TABLE] + [BLOBS, ATTACHMENTS]).each do |table|
    seq = conn.select_value("SELECT pg_get_serial_sequence('#{table}', 'id')")
    next unless seq

    conn.execute("SELECT setval('#{seq}', GREATEST((SELECT COALESCE(MAX(id), 1) FROM #{conn.quote_table_name(table)}), 1))")
  end

  # ---- checks on the copy
  say
  say "== Checks =="
  problems = 0
  cloned_tables.each do |table|
    next if table == ORG_TABLE

    where_new = "t.id >= #{OFFSET}"
    meta[table][:ref].each do |col, target|
      count = conn.select_value(
        "SELECT COUNT(*) FROM #{conn.quote_table_name(table)} t WHERE #{where_new} AND t.#{conn.quote_column_name(col)} IS NOT NULL " \
        "AND NOT EXISTS (SELECT 1 FROM #{conn.quote_table_name(target)} x WHERE x.id = t.#{conn.quote_column_name(col)})"
      ).to_i
      next if count.zero?

      problems += 1
      say "  !! #{count} rows of #{table}.#{col} point to a missing #{target} row"
    end
    meta[table][:text].each do |col|
      count = conn.select_value(
        "SELECT COUNT(*) FROM #{conn.quote_table_name(table)} t WHERE #{where_new} AND t.#{conn.quote_column_name(col)}::text ~* 'ver[őo]c'"
      ).to_i
      say "  !! #{count} rows of #{table}.#{col} still mention the old town name" if count.positive?
    end
  end
  real_emails = conn.select_value(
    "SELECT COUNT(*) FROM #{USERS_TABLE} WHERE decidim_organization_id = #{new_org_id} AND email <> '' AND email NOT LIKE '%@#{DUMMY_DOMAIN}'"
  ).to_i
  say "  Users of the copy with a non-dummy e-mail: #{real_emails}#{ENV['ADMIN_EMAIL'] ? ' (ADMIN_EMAIL is expected)' : ''}"
  say "  Reference problems: #{problems}"

  unless APPLY
    say
    say "DRY RUN: rolling back."
    raise ActiveRecord::Rollback
  end
end

# ------------------------------------------------------------------ report
say
say "== Copied rows =="
report.each { |table, wanted_count, copied| say format("   %-60s %7d / %d", table, copied, wanted_count) }
say
say "== Text rewriting =="
rewriter.counts.each { |k, v| say "   #{k}: #{v}" }
unless stats.empty?
  say
  say "== References that could not be mapped (look at these) =="
  stats.sort.each { |k, v| say "   #{v}x  #{k}" }
end
unless json_id_keys.empty?
  say
  say "== JSON columns with *_id keys (ids inside JSON are NOT remapped, except components.step_settings) =="
  json_id_keys.sort.each { |where, keys| say "   #{where}: #{keys.to_a.sort.join(', ')}" }
end

if APPLY
  say
  say "Copying #{blob_jobs.size} files ..."
  failed = 0
  blob_jobs.each do |blob, new_key|
    unless blob.service.exist?(blob.key)
      failed += 1
      say "   missing file for blob #{blob.id} (#{blob.filename}); the copy has a broken file"
      next
    end
    blob.open { |file| blob.service.upload(new_key, file, checksum: blob.checksum) }
  rescue StandardError => e
    failed += 1
    say "   could not copy blob #{blob.id}: #{e.class}: #{e.message}"
  end
  say "Files copied: #{blob_jobs.size - failed}, failed: #{failed}"
  say
  say "== Done =="
  say "New organization id: #{new_org_id}, host: #{NEW_HOST}"
  say "All copied users have the password: #{password}"
  admins = user_plan.values.select { |u| u[:admin] }.map { |u| u[:email] }
  say "Admin logins: #{admins.join(', ')}"
else
  say
  say "Nothing was written. Run again with APPLY=1 when the report looks right."
end
