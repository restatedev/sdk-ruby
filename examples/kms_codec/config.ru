# frozen_string_literal: true

# Kept apart from examples/config.ru, as it needs AWS at startup. See main.rb to run it.

require_relative 'main'

run ENCRYPTED_ENDPOINT.app
