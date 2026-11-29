@{
    SchemaVersion = 1
    # Read-only tracking manifest for non-bundled Hermes plugins.
    # Leave Plugins empty to inspect live non-bundled plugins as untracked without
    # committing machine-local plugins into the repository.
    #
    # Declared entry schema (hashtable items in Plugins):
    #   Name       = 'example-plugin'         # Required: lowercase plugin identifier
    #   Enabled    = $true                    # Required: expected enabled state ($true/$false)
    #   Key        = 'example-plugin'         # Optional: relative path under plugins/ ('<name>' or '<category>/<name>')
    #   Kind       = 'standalone'             # Optional: 'standalone', 'model-provider', or 'ANY'
    #   Source     = 'catalog:official'       # Optional: expected source identifier, HTTPS repo URL, or 'ANY'
    #   Provenance = 'catalog'                # Optional: 'catalog', 'git', 'self-cloned', 'manual', or 'ANY'
    #   Version    = 'ANY'                    # Optional: expected manifest version or 'ANY'
    #   Revision   = 'ANY'                    # Optional: expected commit SHA (7-40 hex) or 'ANY'
    Plugins       = @()
}
