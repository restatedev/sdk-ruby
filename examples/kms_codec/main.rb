# frozen_string_literal: true

# Encrypts journal values with the AWS KMS codec in codec.rb, set on the endpoint and on the
# ingress client with journal_value_codec. kms_codec/config.ru serves the endpoint.
# Both need kms:GenerateDataKey and kms:Decrypt on the key.
#
#   cd examples
#   export KMS_KEY_ID=alias/my-key
#   bundle exec falcon serve --bind http://localhost:9080 -n 1 -c kms_codec/config.ru
#   restate deployments register http://localhost:9080
#   bundle exec ruby kms_codec/main.rb save alice 'my secret'
#   bundle exec ruby kms_codec/main.rb read alice

require 'restate'
require 'aws-sdk-kms'
require_relative 'codec'

# A virtual object whose input, output, state and run results are all encrypted.
class SecretNotes < Restate::VirtualObject
  handler def save(note)
    Restate.set('note', note)
    Restate.run_sync('audit') { "saved #{note.bytesize} bytes" }
  end

  shared def read
    Restate.get('note')
  end
end

key_id = ENV.fetch('KMS_KEY_ID') do
  raise 'set KMS_KEY_ID to the ID, ARN or alias of the KMS key that wraps the DEKs'
end
KMS_CODEC = KmsCodec.new(Aws::KMS::Client.new, key_id)

ENCRYPTED_ENDPOINT = Restate.endpoint(SecretNotes, journal_value_codec: KMS_CODEC)

USAGE = 'usage: main.rb save KEY NOTE | read KEY'

if $PROGRAM_NAME == __FILE__
  # Request bodies and responses are encrypted too, so the client needs the same codec.
  client = Restate::Client.new(ingress_url: 'http://localhost:8080', journal_value_codec: KMS_CODEC)
  case ARGV
  in ['save', key, note]
    puts client.object(SecretNotes, key).save(note)
  in ['read', key]
    p client.object(SecretNotes, key).read
  else
    abort USAGE
  end
end
