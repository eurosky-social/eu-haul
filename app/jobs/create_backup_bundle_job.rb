# CreateBackupBundleJob - Creates downloadable backup bundle from downloaded data
#
# This job creates a ZIP archive of the account's data:
# - Repository (CAR file)
# - All blobs (images, videos, etc.)
# - With the spaces move on, the account's atproto spaces (SpaceBackupService)
# - Metadata file with migration info
#
# The bundle is created from already-downloaded data (DownloadAllDataJob) and:
# 1. Provides users with a backup before migration
# 2. Allows users to download their data
# 3. Stored for 24 hours then auto-deleted
#
# Flow:
# 1. Verify downloaded data exists
# 2. Create backup bundle directory
# 3. Create ZIP archive with all data
# 4. Create metadata file (JSON)
# 5. Update migration record with bundle path
# 6. Send email notification to user
# 7. Advance to backup_ready status
#
# Bundle Structure:
#   backup-{did}-{timestamp}.zip
#   ├── repo.car              (repository export)
#   ├── blobs/
#   │   ├── {cid1}
#   │   ├── {cid2}
#   │   └── ...
#   ├── spaces/               (with the spaces move on; see SpaceBackupService)
#   │   ├── index.json
#   │   └── {n}/settings.star, repo.star, blobs/{cid}
#   └── metadata.json         (migration info, DID, handles, timestamp)
#
# Storage:
#   tmp/bundles/{token}/backup.zip
#
# Cleanup:
#   Bundles are deleted after 24 hours by CleanupBackupBundleJob
#
# Error Handling:
# - Missing data: fail with error
# - ZIP creation failure: retry with backoff
# - Email failure: log warning but continue
# - Overall failure: mark migration as failed
#
# Usage:
#   CreateBackupBundleJob.perform_later(migration.id)

require 'zip'

class CreateBackupBundleJob < ApplicationJob
  queue_as :migrations

  # Retry configuration
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(migration_id)
    migration = Migration.find(migration_id)
    logger.info("Creating backup bundle for migration #{migration.token} (DID: #{migration.did})")

    # Idempotency check: Skip if already past this stage
    if migration.status != 'pending_backup'
      logger.info("Migration #{migration.token} is already at status '#{migration.status}', skipping backup bundle creation")
      return
    end

    # Step 1: Verify downloaded data exists
    unless migration.downloaded_data_path.present? && Dir.exist?(migration.downloaded_data_path)
      raise "Downloaded data not found at: #{migration.downloaded_data_path}"
    end

    data_dir = Pathname.new(migration.downloaded_data_path)

    # Step 2: Create bundle directory
    bundle_dir = create_bundle_directory(migration)

    # Step 2.1: The account's spaces, all or none (EUR-639)
    staging_dir = bundle_dir.join('staging')
    spaces = SpaceBackupService.new(migration).export(staging_dir)
    migration.merge_progress!('backup_spaces' => spaces.status, 'backup_spaces_count' => spaces.spaces)

    # Step 3: Create metadata file
    metadata_path = create_metadata_file(migration, data_dir, bundle_dir, spaces)

    # Step 4: Create ZIP archive
    bundle_path = create_zip_archive(migration, data_dir, bundle_dir, metadata_path, staging_dir)
    FileUtils.rm_rf(staging_dir)

    # Step 5: Update migration record
    migration.set_backup_bundle_path(bundle_path.to_s)

    # Step 6: Send email notification
    send_backup_ready_email(migration)

    logger.info("Backup bundle created: #{bundle_path} (#{format_bytes(File.size(bundle_path))})")

    # Step 7: Advance to next stage
    migration.advance_to_backup_ready!

  rescue Migration::Aborted => e
    # Cancelled, failed or completed underneath us - stop without retrying
    logger.warn(e.message)

  rescue StandardError => e
    logger.error("Backup bundle creation failed for migration #{migration&.id || migration_id}: #{e.message}")
    logger.error(e.backtrace.join("\n"))

    if migration
      migration.reload
      migration.mark_failed!("Backup bundle creation failed: #{e.message}", error_code: :generic)
    end

    raise
  end

  private

  # Create directory for bundle storage
  def create_bundle_directory(migration)
    bundle_dir = Rails.root.join('tmp', 'bundles', migration.token)

    # Clean up any existing bundle
    FileUtils.rm_rf(bundle_dir) if Dir.exist?(bundle_dir)

    # Create fresh directory
    FileUtils.mkdir_p(bundle_dir)

    bundle_dir
  end

  # Create metadata JSON file
  def create_metadata_file(migration, data_dir, bundle_dir, spaces)
    # Calculate statistics
    repo_size = File.exist?(data_dir.join('repo.car')) ? File.size(data_dir.join('repo.car')) : 0
    blobs_dir = data_dir.join('blobs')
    blob_count = Dir.exist?(blobs_dir) ? Dir.glob(blobs_dir.join('*')).length : 0
    total_blob_size = 0

    if Dir.exist?(blobs_dir)
      Dir.glob(blobs_dir.join('*')).each do |blob_file|
        total_blob_size += File.size(blob_file) if File.file?(blob_file)
      end
    end

    metadata = {
      migration_token: migration.token,
      did: migration.did,
      old_handle: migration.old_handle,
      new_handle: migration.new_handle,
      old_pds_host: migration.old_pds_host,
      new_pds_host: migration.new_pds_host,
      created_at: Time.current.iso8601,
      expires_at: 24.hours.from_now.iso8601,
      data: {
        repo_size_bytes: repo_size,
        blob_count: blob_count,
        total_blob_size_bytes: total_blob_size,
        total_size_bytes: repo_size + total_blob_size
      },
      spaces: { status: spaces.status, count: spaces.spaces, files: spaces.files },
      # The public repo and its files, and the spaces when they could all be
      # exported. Never preferences or direct messages (EUR-639).
      not_included: (spaces.included? ? [] : %w[spaces]) + %w[preferences direct_messages],
      instructions: instructions(spaces)
    }

    metadata_path = bundle_dir.join('metadata.json')
    File.write(metadata_path, JSON.pretty_generate(metadata))

    logger.info("Metadata created: repo=#{format_bytes(repo_size)}, " \
                "blobs=#{blob_count} (#{format_bytes(total_blob_size)})")

    metadata_path
  end

  def instructions(spaces)
    public_part = "This backup contains your public repository (repo.car: your posts and other public records) " \
                  "and its files (blobs/)."
    spaces_part = if spaces.included?
                    " It also contains your atproto spaces (spaces/: private posts, groups and other content only " \
                      'some people can see): your records and files in each space, and the settings of the spaces ' \
                      'you run, including their member lists. See spaces/index.json. It does not contain your ' \
                      'preferences or your direct messages, so it cannot restore those.'
                  else
                    ' It does not contain your atproto spaces (private posts, groups and other content only some ' \
                      'people can see), your preferences or your direct messages, so it cannot restore those.'
                  end
    "#{public_part}#{spaces_part} Keep this file safe. This backup will be available for download for 24 hours."
  end

  # Create ZIP archive
  def create_zip_archive(migration, data_dir, bundle_dir, metadata_path, staging_dir)
    bundle_path = bundle_dir.join('backup.zip')

    logger.info("Creating ZIP archive: #{bundle_path}")

    Zip::File.open(bundle_path, create: true) do |zipfile|
      # Add metadata file
      zipfile.add('metadata.json', metadata_path)

      # Add repository CAR file
      repo_path = data_dir.join('repo.car')
      if File.exist?(repo_path)
        zipfile.add('repo.car', repo_path)
        logger.debug("Added repo.car (#{format_bytes(File.size(repo_path))})")
      end

      # Add all blobs
      blobs_dir = data_dir.join('blobs')
      if Dir.exist?(blobs_dir)
        blob_count = 0
        Dir.glob(blobs_dir.join('*')).each do |blob_file|
          next unless File.file?(blob_file)

          blob_name = File.basename(blob_file)
          zipfile.add("blobs/#{blob_name}", blob_file)
          blob_count += 1

          # Log progress every 100 blobs
          logger.debug("Added #{blob_count} blobs...") if (blob_count % 100).zero?
        end

        logger.info("Added #{blob_count} blobs to archive")
      end

      # Add the spaces (SpaceBackupService)
      spaces_dir = staging_dir.join('spaces')
      if Dir.exist?(spaces_dir)
        Dir.glob(spaces_dir.join('**', '*')).sort.each do |file|
          next unless File.file?(file)

          zipfile.add(Pathname.new(file).relative_path_from(staging_dir).to_s, file)
        end
      end
    end

    bundle_path
  end

  # Send email notification
  def send_backup_ready_email(migration)
    MigrationMailer.backup_ready(migration).deliver_later
  rescue StandardError => e
    # Don't fail the job if email fails, just log it
    logger.warn("Failed to send backup ready email: #{e.message}")
  end

  # Format bytes for human-readable output
  def format_bytes(bytes)
    return "0 B" if bytes.zero?

    units = ['B', 'KB', 'MB', 'GB', 'TB']
    exp = (Math.log(bytes) / Math.log(1024)).to_i
    exp = [exp, units.length - 1].min

    value = bytes.to_f / (1024 ** exp)
    "#{value.round(2)} #{units[exp]}"
  end
end
