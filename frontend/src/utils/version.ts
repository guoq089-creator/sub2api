const SEMANTIC_VERSION_PREFIX = /^v?(\d+\.\d+\.\d+)/

/**
 * Return the short, user-facing version label.
 *
 * Backend builds may expose decorated versions such as
 * "0.2.27-mochenke-r14-model-allowlist". Sidebar branding only needs the
 * semantic version while the full value remains available in admin details.
 */
export function compactVersionLabel(value?: string | null): string {
  const version = String(value ?? '').trim()
  if (!version) return ''

  const match = version.match(SEMANTIC_VERSION_PREFIX)
  if (match) return `v${match[1]}`

  return version.startsWith('v') ? version : `v${version}`
}
