# frozen_string_literal: true

# The reasons a cell of the spelling matrix may differ from the direct call, by row category (ADR-132's slices and
# decisions). The generated pins name one per exception; a hand-written reason that names an issue replaces it.
module ReflectiveSpellingMatrix
  SENDER = "S1/S4: this site reads the call through this sender differently from the direct call"
  PUBLIC_SEND = "D2: this site reads `public_send` apart from `send`"
  STRING_NAME = "S2: this site reads a String name differently from a Symbol name"
  NO_LITERAL_NAME = "D1/S5: a name no literal fixes, answered by this site's own conservatism"
  NESTED = "S1: a nested sender does not unwrap here as Ruby does"
  HANDLE = "S6: a method-handle chain is not read here as the call it makes"
  BLOCK_PASS = "S6: a block-pass is not read here as the call it makes"
  OWN_SEND = "WD3/S3: a class's own `send` is not `Kernel#send`; a site that types or reports checks the receiver"

  # Site-specific reasons.
  REFERENCES_NO_CODE_ARGUMENT = "#3566: the row hands the word to no string evaluator (no String argument, or a " \
                                "literal name that is not an evaluator), so the occurrence scan rightly reads no code"
  SURFACE_WRITE_NV = "ADR-137 WD5 NV (#3774): a verb reached through a name no literal fixes, or through a " \
                     "block-pass, files no surface-write row; the stated residual"

  CATEGORY_REASONS = {
    sender: :SENDER, public_send: :PUBLIC_SEND, string_name: :STRING_NAME, no_literal_name: :NO_LITERAL_NAME,
    nested: :NESTED, handle: :HANDLE, block_pass: :BLOCK_PASS, own_send: :OWN_SEND
  }.freeze
end
