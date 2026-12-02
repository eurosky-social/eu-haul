# SpaceBackupService - the account's atproto spaces for the backup bundle
#
# Exports, per space listed on the old PDS, what the move carries
# (SpaceTransferService) as files the PDS import calls take back:
#
#   spaces/index.json              which space is in which folder
#   spaces/<n>/settings.star       settings of a space the account runs:
#                                  policy, member list, writer set
#                                  (com.atproto.space.exportSpaceMeta)
#   spaces/<n>/repo.star           the account's own repo in the space
#                                  (com.atproto.space.getRepo)
#   spaces/<n>/blobs/<cid>         the files that repo references
#
# All or nothing: if any space can't be exported the bundle holds none, so
# what the bundle and the pages say it holds stays true. The member lists
# are other people's identifiers; the privacy policy says so (EUR-639).
#
# Usage:
#   result = SpaceBackupService.new(migration, goat: goat).export(staging_dir)
#   result.status # => 'included', 'none' or 'not_included'
class SpaceBackupService
  Result = Struct.new(:status, :spaces, :files, :error, keyword_init: true) do
    def included?
      status == 'included'
    end
  end

  attr_reader :migration, :goat, :logger

  def initialize(migration, goat: GoatService.new(migration), logger: Rails.logger)
    @migration = migration
    @goat = goat
    @logger = logger
  end

  # Writes the spaces into dir/spaces. Never raises: a failure leaves no
  # spaces folder and is reported as not_included.
  def export(dir)
    return Result.new(status: 'not_included', spaces: 0, files: 0, error: 'spaces move off') unless EuroskyConfig.move_spaces?

    root = Pathname.new(dir).join('spaces')
    refs = begin
      goat.list_spaces(:old).map { |entry| entry['space'] }.compact.uniq
    rescue GoatService::SpacesUnsupportedError
      [] # a PDS without spaces holds none
    end
    return Result.new(status: 'none', spaces: 0, files: 0) if refs.empty?

    files = 0
    index = refs.each_with_index.map do |ref, n|
      folder = root.join(n.to_s)
      own = GoatService.space_authority(ref) == migration.did
      move_into(goat.export_space_meta(ref), folder.join('settings.star')) if own
      has_repo = move_into(goat.export_space_repo(ref), folder.join('repo.star'))
      cids = has_repo ? goat.list_space_blobs(ref) : []
      cids.each { |cid| move_into(goat.download_space_blob(ref, cid), folder.join('blobs', cid)) }
      files += cids.length
      { space: ref, folder: "spaces/#{n}", settings: own, repo: has_repo, files: cids.length }
    end
    FileUtils.mkdir_p(root)
    File.write(root.join('index.json'), JSON.pretty_generate(index))

    logger.info("[SpaceBackup] #{migration.token}: #{refs.length} spaces, #{files} files in the backup")
    Result.new(status: 'included', spaces: refs.length, files: files)
  rescue StandardError => e
    logger.warn("[SpaceBackup] #{migration.token}: spaces left out of the backup: #{e.class}: #{e.message}")
    FileUtils.rm_rf(root) if root
    Result.new(status: 'not_included', spaces: 0, files: 0, error: e.message.to_s.truncate(500))
  end

  private

  # Moves a downloaded file into the staging folder; false when there was none
  def move_into(path, target)
    return false unless path

    FileUtils.mkdir_p(File.dirname(target))
    FileUtils.mv(path, target)
    true
  end
end
