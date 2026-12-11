# API key catalog starter

Template for an API level 3 `book_info` add-on that stores a user's API key safely in the system keychain (`settings` type `secret` + `koona.secret.get`), exposes a region dropdown in settings (`settings` type `choice`), and batches ISBN queries with `koona.http.all`.
