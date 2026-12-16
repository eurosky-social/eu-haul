# frozen_string_literal: true

require 'rails_helper'

# The reference PDS refuses a handle on its own domains when the name before
# the domain is shorter than 3 or longer than 18 characters
# (ensureHandleServiceConstraints: "Handle too short", "Handle too long").
# Nothing told the user until createAccount failed, after email verification.
RSpec.describe GoatService do
  let(:domains) { ['.eurosky.social', '.mu.social'] }

  describe '.handle_name_length_problem' do
    def problem(handle, on: domains)
      described_class.handle_name_length_problem(handle, on)
    end

    it 'finds a name under 3 characters too short, on the domain it sits on' do
      expect(problem('a.eurosky.social')).to eq([:too_short, '.eurosky.social'])
      expect(problem('ab.mu.social')).to eq([:too_short, '.mu.social'])
    end

    it 'finds a name over 18 characters too long' do
      expect(problem("#{'a' * 19}.mu.social")).to eq([:too_long, '.mu.social'])
    end

    it 'accepts every length from 3 to 18' do
      (3..18).each do |length|
        expect(problem("#{'a' * length}.eurosky.social")).to be_nil
      end
    end

    it 'counts the name only, not the domain' do
      expect(problem('abc.mu.social')).to be_nil
    end

    it 'leaves a handle on another domain alone, whatever its length' do
      expect(problem('ab.cd')).to be_nil
      expect(problem('a.example.com')).to be_nil
      expect(problem("#{'a' * 30}.example.com")).to be_nil
    end

    it 'leaves a dotted name on a domain to the check for that' do
      expect(problem('a.b.eurosky.social')).to be_nil
    end

    it 'has nothing to say when the domains are unknown' do
      expect(problem('ab.eurosky.social', on: nil)).to be_nil
      expect(problem('ab.eurosky.social', on: [])).to be_nil
    end
  end

  describe '.name_on_domains' do
    it 'splits a handle into its name and its domain' do
      expect(described_class.name_on_domains('alice.mu.social', domains)).to eq(['alice', '.mu.social'])
    end

    it 'is nil for a handle that is not one name on a domain' do
      expect(described_class.name_on_domains('alice.example.com', domains)).to be_nil
      expect(described_class.name_on_domains('alice.mu.social.eurosky.social', domains)).to be_nil
      expect(described_class.name_on_domains('eurosky.social', domains)).to be_nil
    end
  end
end
