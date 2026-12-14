# Import third-party packages locally

In Settings → Git → Local Packages, choose Import Third-Party Packages and select up to 16 `.deb` files. In a conversation, the same action is available in the More menu for a message with `.deb` attachments and selects all its package attachments.

Choose a local copy of the APT repository from the workspaces or from Files. Its root must already contain a real `debs/` directory. Preview shows the package identifier, version, architecture, section and full SHA-256. The hash identifies bytes; it does not establish the identity of the package author. Import must be confirmed separately.

A matching package version and architecture with identical bytes is skipped. Different bytes with the same identity block the batch; other versions are retained. For repositories with `section-overrides.tsv`, equivalent versions also conflict across architectures, as required by the repository’s scripts. Existing sections are kept. Select a section on the preview row before importing a new identifier into a repository that uses overrides. Without an override table the package must supply its own `Section`.

Import writes only the approved local files and, if needed, adds entries to the existing section table. It does not extract or install payloads, execute package scripts, rebuild the APT index, commit, push, or publish. Run the repository’s normal index generation and release checks before publishing separately. This is not the release-build publishing flow; it neither accepts build receipts nor weakens their digest checks.
