# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'woods/extraction/declaration_table'

RSpec.describe Woods::Extraction::DeclarationTable do
  it 'produces the same digest when only method bodies or comments change' do
    v1 = <<~RUBY
      class User < ApplicationRecord
        has_many :posts
        validates :email, presence: true

        def greeting(name)
          "Hello, \#{name}"
        end

        private def normalize
          self.email = email.downcase
        end
      end
    RUBY

    v2 = <<~RUBY
      # Updated comment
      class User < ApplicationRecord
        has_many :posts
        validates :email, presence: true

        def greeting(name)
          # changed body
          "Hi there, \#{name}!"
        end

        private def normalize
          self.email = email.strip.downcase
        end
      end
    RUBY

    expect(described_class.digest_for(v1)).not_to be_nil
    expect(described_class.digest_for(v1)).to eq(described_class.digest_for(v2))
  end

  it 'changes the digest when a method name, params, visibility, macro, superclass, or constant changes' do
    base = <<~RUBY
      class User < ApplicationRecord
        has_many :posts
        def greet(name) = name
      end
    RUBY
    base_digest = described_class.digest_for(base)

    variants = [
      "class User < BaseRecord\n  has_many :posts\n  def greet(name) = name\nend\n",
      "class User < ApplicationRecord\n  has_many :posts\n  def greet(name, loud: false) = name\nend\n",
      "class User < ApplicationRecord\n  has_many :posts\n  private\n  def greet(name) = name\nend\n",
      "class User < ApplicationRecord\n  has_many :posts\n  include Auditable\n  def greet(name) = name\nend\n",
      "class User < ApplicationRecord\n  has_many :posts\n  ROLE = :member\n  def greet(name) = name\nend\n",
      "class User < ApplicationRecord\n  has_many :posts\n  def greet(name)\n    const_set(:X, 1)\n  end\nend\n"
    ]

    variants.each do |variant|
      expect(described_class.digest_for(variant)).not_to eq(base_digest)
    end
  end

  it 'returns nil on syntax errors so malformed files never trigger early cutoff' do
    expect(described_class.digest_for("class Broken\n  def foo(\nend")).to be_nil
  end

  it 'round-trips declarations.json on disk' do
    Dir.mktmpdir('woods-decl') do |dir|
      files = { 'app/models/user.rb' => 'abc123', 'app/services/a.rb' => 'def456' }
      described_class.write(dir, files)
      expect(described_class.read(dir)).to eq(files)
    end
  end
end
