# frozen_string_literal: true

# Encrypts journal values with AWS KMS envelope encryption.
#
# Each value is encrypted with AES-256-GCM under a data encryption key (DEK), which is itself
# encrypted ("wrapped") by a KMS key. One DEK encrypts many values and is replaced after 50M of
# them. Values are stored in the RTv1 format:
#
#   "RTv1\0" | wrapped DEK length (u16) | wrapped DEK | IV | ciphertext | auth tag

require 'logger'
require 'openssl'

# Journal value codec writing RTv1 values, with KMS envelope encryption.
class KmsCodec
  PREFIX = "RTv1\0".b.freeze
  HEADER_LENGTH = PREFIX.bytesize + 2
  IV_LENGTH = 12
  TAG_LENGTH = 16
  ROTATE_AFTER = 50_000_000
  ROTATION_RETRY_DELAY = 5 # seconds

  class Error < StandardError; end

  Dek = Struct.new(:key, :wrapped)
  CacheEntry = Struct.new(:mutex, :key)

  LOGGER = Logger.new($stdout, progname: 'KmsCodec')

  def initialize(kms, key_id)
    @kms = kms
    @key_id = key_id
    # Wrapped DEK => CacheEntry. Concurrent decodes of one DEK share a single KMS call, and a
    # failed call removes the entry, so the next decode calls KMS again.
    @decrypting = {}
    @decrypting_mutex = Mutex.new

    @mutex = Mutex.new
    @dek = generate_dek
    @count = 0
    @rotating = false
    @next_rotation = 0
  end

  def encode(bytes) # rubocop:disable Metrics/AbcSize
    dek = @mutex.synchronize do
      @count += 1
      if @count > ROTATE_AFTER && !@rotating && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @next_rotation
        @rotating = true
        Thread.new { rotate }
      end
      @dek
    end

    cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
    cipher.key = dek.key
    iv = cipher.random_iv
    # The ciphertext is followed by the auth tag, as RTv1 stores them.
    ciphertext = cipher.update(bytes) + cipher.final + cipher.auth_tag
    [PREFIX, [dek.wrapped.bytesize].pack('n'), dek.wrapped, iv, ciphertext].join
  end

  def decode(bytes) # rubocop:disable Metrics/AbcSize
    bytes = bytes.b
    raise Error, 'Invalid stored ciphertext prefix' unless bytes.start_with?(PREFIX)
    raise Error, 'Invalid stored ciphertext length' if bytes.bytesize < HEADER_LENGTH

    wrapped_length = bytes.unpack1('n', offset: PREFIX.bytesize)
    iv_offset = HEADER_LENGTH + wrapped_length
    raise Error, 'Invalid stored ciphertext length' if bytes.bytesize < iv_offset + IV_LENGTH + TAG_LENGTH

    cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
    cipher.key = decrypting_key(bytes.byteslice(HEADER_LENGTH, wrapped_length))
    cipher.iv = bytes.byteslice(iv_offset, IV_LENGTH)
    cipher.auth_tag = bytes.byteslice(-TAG_LENGTH..)
    cipher.update(bytes.byteslice((iv_offset + IV_LENGTH)...-TAG_LENGTH)) + cipher.final
  rescue OpenSSL::Cipher::CipherError
    raise Error, 'failed to decrypt journal value'
  end

  private

  def generate_dek
    response = @kms.generate_data_key(key_id: @key_id, key_spec: 'AES_256')
    raise Error, 'wrapped DEK is too long for RTv1' if response.ciphertext_blob.bytesize > 0xFFFF

    dek = Dek.new(response.plaintext, response.ciphertext_blob.b)
    @decrypting_mutex.synchronize { @decrypting[dek.wrapped] = CacheEntry.new(Mutex.new, dek.key) }
    LOGGER.info("Created encrypting DEK with KMS key '#{@key_id}'")
    dek
  end

  def rotate
    dek = begin
      generate_dek
    rescue StandardError => e
      e
    end
    @mutex.synchronize do
      @rotating = false
      if dek.is_a?(Dek)
        @dek = dek
        @count = 0
      else
        @next_rotation = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ROTATION_RETRY_DELAY
        LOGGER.error("Failed to rotate DEK, still using the old one: #{dek.message}")
      end
    end
  end

  # The unwrapped DEK, from the cache or from KMS Decrypt. A failed Decrypt is dropped from the
  # cache, so made-up wrapped DEKs don't fill it.
  def decrypting_key(wrapped)
    entry = @decrypting_mutex.synchronize { @decrypting[wrapped] ||= CacheEntry.new(Mutex.new) }
    entry.mutex.synchronize do
      entry.key ||= begin
        @kms.decrypt(ciphertext_blob: wrapped).plaintext.tap { LOGGER.info('Loaded decrypting DEK') }
      rescue StandardError
        @decrypting_mutex.synchronize { @decrypting.delete(wrapped) if @decrypting[wrapped].equal?(entry) }
        raise
      end
    end
  end
end
