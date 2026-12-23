# Run 

```bash
bundle exec falcon serve --bind http://0.0.0.0:9080 -n 1
```

`kms_codec/` holds `SecretNotes`, with journal values encrypted by AWS KMS. It has its own
`kms_codec/config.ru`, as it needs a KMS key and AWS credentials; see `kms_codec/main.rb` to run it.
