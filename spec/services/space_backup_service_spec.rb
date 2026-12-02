# frozen_string_literal: true

require 'rails_helper'

# The backup bundle holds the account's spaces, all or none (EUR-639)
RSpec.describe SpaceBackupService do
  let(:did) { "did:plc:backup#{SecureRandom.hex(4)}" }
  let(:own) { "at:space/#{did}/com.example.forum/general" }
  let(:other) { 'at:space/did:plc:someoneelse/com.example.forum/main' }
  let(:migration) do
    Migration.create!(email: 'test@example.com', did: did, old_handle: 'test.old.example',
                      old_pds_host: 'https://old.pds.example', new_handle: 'test.new.example',
                      new_pds_host: 'https://new.pds.example', status: :pending_backup)
  end
  let(:goat) { instance_double(GoatService) }
  let(:work) { Rails.root.join('tmp', 'spec_space_backup', SecureRandom.hex(4)) }
  let(:staging) { work.join('staging') }
  let(:service) { described_class.new(migration, goat: goat) }

  def download(name)
    FileUtils.mkdir_p(work.join('dl'))
    work.join('dl', name).to_s.tap { |path| File.write(path, name) }
  end

  before do
    allow(EuroskyConfig).to receive(:move_spaces?).and_return(true)
    allow(goat).to receive(:list_spaces).with(:old).and_return([{ 'space' => own }, { 'space' => other }])
    allow(goat).to receive(:export_space_meta) { |ref| download("meta-#{ref.hash.abs}") }
    allow(goat).to receive(:export_space_repo) { |ref| download("repo-#{ref.hash.abs}") }
    allow(goat).to receive(:list_space_blobs).with(own).and_return(%w[bafyown])
    allow(goat).to receive(:list_space_blobs).with(other).and_return(%w[bafyother1 bafyother2])
    allow(goat).to receive(:download_space_blob) { |_ref, cid| download(cid) }
  end

  after { FileUtils.rm_rf(work) }

  it "exports every space: settings of the account's own, its repo and files, and an index" do
    result = service.export(staging)

    expect(result).to have_attributes(status: 'included', spaces: 2, files: 3)
    index = JSON.parse(File.read(staging.join('spaces', 'index.json')))
    expect(index.map { |entry| entry.values_at('space', 'settings', 'repo', 'files') })
      .to eq([[own, true, true, 1], [other, false, true, 2]])
    expect(File.file?(staging.join('spaces', '0', 'settings.star'))).to be(true)
    expect(File.file?(staging.join('spaces', '1', 'settings.star'))).to be(false)
    expect(File.read(staging.join('spaces', '1', 'blobs', 'bafyother2'))).to eq('bafyother2')
    expect(goat).not_to have_received(:export_space_meta).with(other)
  end

  it 'leaves the downloads nowhere else' do
    service.export(staging)

    expect(Dir.children(work.join('dl'))).to be_empty
  end

  it 'holds no spaces at all when one of them fails' do
    allow(goat).to receive(:download_space_blob).with(other, 'bafyother2')
                                                .and_raise(GoatService::SpaceRequestError, '500')

    result = service.export(staging)

    expect(result).to have_attributes(status: 'not_included', spaces: 0)
    expect(result.error).to include('500')
    expect(Dir.exist?(staging.join('spaces'))).to be(false)
  end

  it 'has nothing to export for an account without spaces, or on a PDS without them' do
    allow(goat).to receive(:list_spaces).with(:old).and_raise(GoatService::SpacesUnsupportedError, 'no')

    expect(service.export(staging).status).to eq('none')
  end

  it 'exports nothing while the spaces move is off' do
    allow(EuroskyConfig).to receive(:move_spaces?).and_return(false)

    expect(service.export(staging).status).to eq('not_included')
    expect(goat).not_to have_received(:list_spaces)
  end
end
