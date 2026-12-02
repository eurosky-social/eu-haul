# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoatService, 'spaces' do
  let(:old_host) { 'https://old.pds.example' }
  let(:new_host) { 'https://new.pds.example' }
  let(:did) { "did:plc:spaces#{SecureRandom.hex(4)}" }
  let(:own_space) { "at:space/#{did}/com.example.forum/general" }
  let(:other_space) { 'at:space/did:plc:someoneelse/com.example.forum/main' }
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: did,
      old_handle: 'test.old.example',
      old_pds_host: old_host,
      new_handle: 'test.new.example',
      new_pds_host: new_host,
      status: :pending_spaces
    )
  end
  let(:goat) { described_class.new(migration) }
  let(:old_client) { double('old PDS client', config: { 'access_token' => 'old-token' }) }
  let(:new_client) { double('new PDS client', config: { 'access_token' => 'new-token' }) }

  before do
    [old_client, new_client].each do |client|
      allow(client).to receive(:check_access)
      allow(client).to receive(:perform_token_refresh) { client.config['access_token'] += '-fresh' }
    end
    allow(goat).to receive(:old_pds_client).and_return(old_client)
    allow(goat).to receive(:new_pds_client).and_return(new_client)
  end

  after { FileUtils.rm_rf(goat.work_dir) }

  def xrpc(host, nsid)
    %r{\A#{Regexp.escape(host)}/xrpc/#{Regexp.escape(nsid)}(\?|\z)}
  end

  # json(spaces: [...]) or json({ error: 'X' }, status: 400)
  def json(body = nil, status: 200, **fields)
    { status: status, body: (body || fields).to_json, headers: { 'Content-Type' => 'application/json' } }
  end

  describe '#list_spaces' do
    it "pages through the account's spaces with its session" do
      stub_request(:get, "#{old_host}/xrpc/com.atproto.space.listSpaces?limit=100")
        .with(headers: { 'Authorization' => 'Bearer old-token' })
        .to_return(json(spaces: [{ space: own_space }], cursor: 'c1'))
      stub_request(:get, "#{old_host}/xrpc/com.atproto.space.listSpaces?limit=100&cursor=c1")
        .to_return(json(spaces: [{ space: other_space }]))

      expect(goat.list_spaces(:old).map { |s| s['space'] }).to eq([own_space, other_space])
    end

    it 'records that the PDS listed the spaces' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces')).to_return(json(spaces: []))

      goat.list_spaces(:old)

      expect(migration.reload.progress_data['spaces_check_old']).to eq('listed')
    end

    it 'renews an expired access token once and asks again' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces'))
        .with(headers: { 'Authorization' => 'Bearer old-token' })
        .to_return(json({ error: 'ExpiredToken', message: 'Token has expired' }, status: 401))
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces'))
        .with(headers: { 'Authorization' => 'Bearer old-token-fresh' })
        .to_return(json(spaces: []))

      expect(goat.list_spaces(:old)).to eq([])
      expect(old_client).to have_received(:perform_token_refresh).once
    end
  end

  # The reference PDS rejects an expired access token with 400 ExpiredToken,
  # not 401 (eu-haul#34). listSpaces read any other client error as "this
  # PDS has no spaces", which would let an account move without its spaces.
  describe 'an access token the PDS rejects with 400 ExpiredToken' do
    it 'renews it once and asks again' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces'))
        .with(headers: { 'Authorization' => 'Bearer old-token' })
        .to_return(json({ error: 'ExpiredToken', message: 'Token has expired' }, status: 400))
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces'))
        .with(headers: { 'Authorization' => 'Bearer old-token-fresh' })
        .to_return(json(spaces: [{ space: own_space }]))

      expect(goat.list_spaces(:old).map { |s| s['space'] }).to eq([own_space])
      expect(old_client).to have_received(:perform_token_refresh).once
    end

    it 'renews it for a download too' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.getBlob'))
        .with(headers: { 'Authorization' => 'Bearer old-token' })
        .to_return(json({ error: 'ExpiredToken', message: 'Token has expired' }, status: 400))
      stub_request(:get, xrpc(old_host, 'com.atproto.space.getBlob'))
        .with(headers: { 'Authorization' => 'Bearer old-token-fresh' })
        .to_return(status: 200, body: 'FILE')

      path = goat.download_space_blob(own_space, 'bafyspacefile')

      expect(File.binread(path)).to eq('FILE')
    end
  end

  # A refresh token can be used once. The threads of a transfer share the
  # client, so when two of them are turned down with the same token, only one
  # may refresh it; the other has to use the result.
  it 'refreshes a token two threads had rejected only once' do
    both_sent = Concurrent::CyclicBarrier.new(2)
    stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces')).to_return do |request|
      if request.headers['Authorization'] == 'Bearer old-token'
        both_sent.wait(5)
        json({ error: 'ExpiredToken', message: 'Token has expired' }, status: 401)
      else
        json(spaces: [])
      end
    end

    threads = Array.new(2) { Thread.new { goat.list_spaces(:old) } }
    expect(threads.map(&:value)).to eq([[], []])
    expect(old_client).to have_received(:perform_token_refresh).once
  end

  # A spaces-capable PDS answers the account's own full-access session with
  # a 200. Any other answer counts as "no spaces" only when the PDS gives the
  # same answer for a method that doesn't exist, and the session works there.
  # Everything else fails closed: an account with spaces must not move
  # without them because of an unexpected error.
  describe '#list_spaces when the PDS does not list the spaces' do
    let(:probe) { xrpc(old_host, GoatService::SPACE_PROBE_NSID) }
    let(:session) { xrpc(old_host, 'com.atproto.server.getSession') }

    before { stub_request(:get, session).to_return(json(did: did, handle: 'test.old.example')) }

    def list_spaces_answers(response)
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces')).to_return(response)
    end

    it 'counts 501 MethodNotImplemented as no spaces when an unknown method gets the same' do
      not_implemented = json({ error: 'MethodNotImplemented', message: 'Method Not Implemented' }, status: 501)
      list_spaces_answers(not_implemented)
      stub_request(:get, probe).to_return(not_implemented)

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpacesUnsupportedError)
      expect(migration.reload.progress_data['spaces_check_old']).to eq('unsupported: 501 MethodNotImplemented')
    end

    # A reference PDS with no AppView configured
    it 'counts a client error as no spaces when an unknown method gets the same' do
      list_spaces_answers(json({ error: 'InvalidRequest', message: 'No service configured for com.atproto.space.listSpaces' }, status: 400))
      stub_request(:get, probe)
        .to_return(json({ error: 'InvalidRequest', message: "No service configured for #{GoatService::SPACE_PROBE_NSID}" }, status: 400))

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpacesUnsupportedError)
      expect(migration.reload.progress_data['spaces_check_old']).to eq('unsupported: 400 InvalidRequest')
    end

    it 'counts a plain 404 as no spaces when an unknown method gets the same' do
      list_spaces_answers(status: 404, body: 'Not Found')
      stub_request(:get, probe).to_return(status: 404, body: 'Not Found')

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpacesUnsupportedError)
    end

    it 'fails closed on a client error an unknown method does not get' do
      list_spaces_answers(json({ error: 'InvalidRequest', message: 'something else' }, status: 400))
      stub_request(:get, probe).to_return(json({ error: 'MethodNotImplemented' }, status: 501))

      expect { goat.list_spaces(:old) }
        .to raise_error(GoatService::SpacesCheckFailedError, /\ASpaces check failed: .*400 InvalidRequest/)
      expect(migration.reload.progress_data['spaces_check_old']).to eq('failed: 400 InvalidRequest')
    end

    it 'fails closed on a 501 an unknown method does not get' do
      list_spaces_answers(json({ error: 'MethodNotImplemented' }, status: 501))
      stub_request(:get, probe).to_return(json({ error: 'InvalidRequest' }, status: 400))

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpacesCheckFailedError)
    end

    # The same refusal for every method says something about the session,
    # not about spaces
    it 'fails closed when the session does not work there either' do
      forbidden = json({ error: 'Forbidden', message: 'nope' }, status: 403)
      list_spaces_answers(forbidden)
      stub_request(:get, probe).to_return(forbidden)
      stub_request(:get, session).to_return(forbidden)

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpacesCheckFailedError)
    end

    it 'fails closed when the unknown method cannot be asked' do
      list_spaces_answers(json({ error: 'InvalidRequest' }, status: 400))
      stub_request(:get, probe).to_timeout

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpacesCheckFailedError)
    end

    it 'renews a token refused as 400 InvalidToken once and asks again' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces'))
        .with(headers: { 'Authorization' => 'Bearer old-token' })
        .to_return(json({ error: 'InvalidToken', message: 'Bad token scope' }, status: 400))
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listSpaces'))
        .with(headers: { 'Authorization' => 'Bearer old-token-fresh' })
        .to_return(json(spaces: [{ space: own_space }]))

      expect(goat.list_spaces(:old).map { |s| s['space'] }).to eq([own_space])
      expect(old_client).to have_received(:perform_token_refresh).once
    end

    # A refused session says nothing about spaces: retried by the job, never
    # compared with the unknown method (which would refuse it too)
    it 'does not read a token refused even after a refresh as no spaces' do
      list_spaces_answers(json({ error: 'InvalidToken', message: 'Bad token scope' }, status: 400))

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpaceRequestError)
      expect(a_request(:get, probe)).not_to have_been_made
    end

    it 'does not hide a server failure' do
      list_spaces_answers(json({ error: 'InternalServerError' }, status: 500))

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpaceRequestError)
      expect(a_request(:get, probe)).not_to have_been_made
    end

    it 'does not check a failure on a later page' do
      stub_request(:get, "#{old_host}/xrpc/com.atproto.space.listSpaces?limit=100")
        .to_return(json(spaces: [{ space: own_space }], cursor: 'c1'))
      stub_request(:get, "#{old_host}/xrpc/com.atproto.space.listSpaces?limit=100&cursor=c1")
        .to_return(json({ error: 'InvalidCursor' }, status: 400))

      expect { goat.list_spaces(:old) }.to raise_error(GoatService::SpaceRequestError)
      expect(a_request(:get, probe)).not_to have_been_made
    end
  end

  describe 'importing into a PDS without spaces' do
    let(:archive) { goat.work_dir.join('meta.star').tap { |p| File.binwrite(p, 'STAR-ARCHIVE') } }

    it 'raises SpacesUnsupportedError' do
      stub_request(:post, "#{new_host}/xrpc/com.atproto.space.importSpaceMeta")
        .to_return(json({ error: 'MethodNotImplemented', message: 'Method Not Implemented' }, status: 501))

      expect { goat.import_space_meta(archive) }.to raise_error(GoatService::SpacesUnsupportedError)
    end
  end

  describe '#export_space_repo' do
    it "saves the account's repo in the space" do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.getRepo'))
        .with(query: { space: own_space, repo: did }, headers: { 'Authorization' => 'Bearer old-token' })
        .to_return(status: 200, body: 'STAR-ARCHIVE', headers: { 'Content-Type' => GoatService::SPACE_ARCHIVE_TYPE })

      path = goat.export_space_repo(own_space)

      expect(File.binread(path)).to eq('STAR-ARCHIVE')
    end

    it 'returns nil when the account has no repo in the space' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.getRepo'))
        .to_return(json({ error: 'RepoNotFound', message: 'Repo not found' }, status: 400))

      expect(goat.export_space_repo(own_space)).to be_nil
    end
  end

  describe '#import_space_repo' do
    let(:archive) { goat.work_dir.join('repo.star').tap { |p| File.binwrite(p, 'STAR-ARCHIVE') } }

    it 'posts the archive to the new PDS' do
      stub = stub_request(:post, "#{new_host}/xrpc/com.atproto.space.importRepo")
             .with(body: 'STAR-ARCHIVE',
                   headers: { 'Content-Type' => GoatService::SPACE_ARCHIVE_TYPE, 'Authorization' => 'Bearer new-token' })
             .to_return(status: 200, body: '')

      goat.import_space_repo(archive)

      expect(stub).to have_been_requested
    end

    it 'raises SpaceImportRejectedError when the new PDS refuses the data' do
      stub_request(:post, "#{new_host}/xrpc/com.atproto.space.importRepo")
        .to_return(json({ error: 'InvalidRepoFile', message: 'record is not canonical DRISL' }, status: 400))

      expect { goat.import_space_repo(archive) }.to raise_error(GoatService::SpaceImportRejectedError, /InvalidRepoFile|DRISL/)
    end

    it 'raises a retryable error on a server failure' do
      stub_request(:post, "#{new_host}/xrpc/com.atproto.space.importRepo")
        .to_return(json({ error: 'InternalServerError' }, status: 500))

      expect { goat.import_space_repo(archive) }.to raise_error(GoatService::SpaceRequestError)
    end
  end

  describe '#list_space_blobs and #download_space_blob' do
    it 'lists and downloads the files of the account\'s repo in a space' do
      stub_request(:get, xrpc(old_host, 'com.atproto.space.listBlobs'))
        .with(query: { space: own_space, repo: did, limit: '1000' })
        .to_return(json(cids: %w[bafyone bafytwo]))
      stub_request(:get, xrpc(old_host, 'com.atproto.space.getBlob'))
        .with(query: { space: own_space, repo: did, cid: 'bafyone' })
        .to_return(status: 200, body: 'IMAGE', headers: { 'Content-Type' => 'image/png' })

      expect(goat.list_space_blobs(own_space)).to eq(%w[bafyone bafytwo])

      path = goat.download_space_blob(own_space, 'bafyone')
      expect(File.basename(path)).to eq('bafyone')
      expect(File.binread(path)).to eq('IMAGE')
    end
  end

  # A failed download must not take an earlier, complete copy with it: after
  # completion that copy is the only one (INF-140).
  it 'keeps an earlier copy of a space file when a new download fails' do
    stub_request(:get, xrpc(old_host, 'com.atproto.space.getBlob'))
      .with(query: { space: own_space, repo: did, cid: 'bafykept' })
      .to_return(status: 200, body: 'IMAGE').then
      .to_return(status: 500, body: { error: 'InternalServerError' }.to_json)

    path = goat.download_space_blob(own_space, 'bafykept')
    expect { goat.download_space_blob(own_space, 'bafykept') }.to raise_error(GoatService::SpaceRequestError)

    expect(File.binread(path)).to eq('IMAGE')
    expect(File.exist?("#{path}.part")).to be(false)
  end

  describe '.space_authority' do
    it 'reads the authority DID from a space reference' do
      expect(described_class.space_authority(own_space)).to eq(did)
      expect(described_class.space_authority('not a space')).to be_nil
    end

    it 'still reads the alpha-branch form' do
      expect(described_class.space_authority("at://#{did}/space/com.example.forum/general")).to eq(did)
    end

    it 'ignores a public record URI' do
      expect(described_class.space_authority("at://#{did}/app.bsky.feed.post/abc")).to be_nil
    end
  end
end
