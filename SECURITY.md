# Security Policy

## Reporting a vulnerability

Please report security vulnerabilities privately through GitHub Security Advisories:

https://github.com/anomalyco/witness/security/advisories/new

Do not open a public issue for an undisclosed vulnerability. Include a description of the issue, the Witness version or commit SHA, your device and iOS version, and minimal steps or a sample file to reproduce it. Use synthetic recordings or remove sensitive content before sharing a sample.

## Scope and trust model

- **Wi-Fi offload:** When you start offload, Witness advertises a local HTTP server using Bonjour. Anyone who can reach the server can browse and download available recordings if the optional six-digit PIN is off. The PIN limits access, but HTTP leaves both the PIN and recordings visible to anyone intercepting traffic. Use a trusted network, enable the PIN, and stop the server when finished.
- **File inputs:** Witness reads `.witness` packages and imports `.cube` color lookup tables. Only open files from sources you trust. Please report crashes, unexpected file access, or cases where a path or symbolic link exposes files outside a recording.
- **Recording storage:** Witness saves recordings on the device or in a folder you select, including on an external drive. Bundles may contain video, audio, face geometry, room scans, transcripts, and location data. Check the contents before sharing and protect any copies you export. A bundle’s SHA-256 manifest can detect corruption but does not authenticate its author.
