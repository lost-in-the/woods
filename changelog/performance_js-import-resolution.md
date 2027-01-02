- Resolve JavaScript and TypeScript imports once per extracted module and stop
  checking candidate paths at the first match. Import metadata and graph edges
  retain their existing order and resolution precedence.
