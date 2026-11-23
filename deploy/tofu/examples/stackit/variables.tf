variable "stackit_project_id" {
  description = "STACKIT project UUID to deploy into."
  type        = string
}

variable "stackit_key_path" {
  description = "Path to Stackit service account key JSON file for provider authentication. Mark as sensitive — do not commit."
  type        = string
  sensitive   = true
}

variable "ssh_public_key" {
  description = "SSH public key injected into the VM for operator access."
  type        = string
}

variable "environment" {
  description = "Deployment environment label (e.g. dev, staging, prod). Used in resource names."
  type        = string
  default     = "dev"
}

variable "region" {
  description = "STACKIT region to deploy into (e.g. eu01)."
  type        = string
  default     = "eu01"
}

variable "availability_zone" {
  description = "STACKIT availability zone for the VM (e.g. eu01-1)."
  type        = string
  default     = "eu01-1"
}

variable "network_cidr" {
  description = "IPv4 CIDR block for the Nebu network."
  type        = string
  default     = "10.0.0.0/24"
}

variable "vm_plan_id" {
  description = "STACKIT compute machine type / plan ID. Run `stackit compute server machine-types list` to find available plan IDs for your region."
  type        = string
  default     = "g2i.2"
}

# go-removal-cleanup: gateway_cpu_limit / gateway_memory_limit were removed — the
# Go gateway container no longer exists. Server is the single application container.
variable "server_cpu_limit" {
  description = "CPU limit for the Elixir server container (Docker Compose deploy.resources.limits.cpus). Default suits a g2i.2 VM (4 vCPU). BEAM scheduler uses multiple cores under load."
  type        = string
  default     = "1.50"
}

variable "server_memory_limit" {
  description = "Memory limit for the Elixir server container (Docker Compose deploy.resources.limits.memory). Default suits a g2i.2 VM (8 GB RAM). BEAM VM allocates aggressively — set this to avoid OOM kills."
  type        = string
  default     = "2g"
}

variable "dex_cpu_limit" {
  description = "CPU limit for the Dex container (Docker Compose deploy.resources.limits.cpus). Only relevant when oidc_mode = 'dex'."
  type        = string
  default     = "0.25"
}

variable "dex_memory_limit" {
  description = "Memory limit for the Dex container (Docker Compose deploy.resources.limits.memory). Only relevant when oidc_mode = 'dex'."
  type        = string
  default     = "128m"
}

variable "element_cpu_limit" {
  description = "CPU limit for the Element Web container (Docker Compose deploy.resources.limits.cpus). Only relevant when enable_element_web = true."
  type        = string
  default     = "0.25"
}

variable "element_memory_limit" {
  description = "Memory limit for the Element Web container (Docker Compose deploy.resources.limits.memory). Only relevant when enable_element_web = true."
  type        = string
  default     = "128m"
}

variable "enable_media_gateway" {
  description = "When true, configures the server container with S3-compatible object storage so it serves the /_matrix/media endpoints from the bucket, and creates the bucket. go-removal-cleanup: there is no longer a separate media container — server handles media. Requires s3_access_key, s3_secret_key, s3_bucket, s3_endpoint."
  type        = bool
  default     = false
}

variable "s3_access_key" {
  description = "Access key for the S3-compatible object store (StackIT Object Store or MinIO). Required when enable_media_gateway = true."
  type        = string
  sensitive   = true
  default     = ""
}

variable "s3_secret_key" {
  description = "Secret key for the S3-compatible object store. Required when enable_media_gateway = true."
  type        = string
  sensitive   = true
  default     = ""
}

variable "s3_endpoint" {
  description = "S3-compatible object store endpoint (without https://, e.g. 'object.storage.eu01.onstackit.cloud'). Required when enable_media_gateway = true."
  type        = string
  default     = "object.storage.eu01.onstackit.cloud"
}

variable "s3_bucket" {
  description = "S3 bucket name for media storage. Required when enable_media_gateway = true."
  type        = string
  default     = "nebu-media"
}

# go-removal-cleanup: media_cpu_limit / media_memory_limit were removed — the Go
# media container no longer exists. Server serves /_matrix/media itself.
variable "alb_plan_id" {
  description = "STACKIT load balancer plan ID. Run `stackit load-balancer plans list` to find available plans. p10 is the smallest billable plan."
  type        = string
  default     = "p10"
}

variable "ubuntu_image_id" {
  description = "STACKIT image ID for Ubuntu 24.04 LTS in the target region. Look up the current ID in the STACKIT portal under Compute > Images."
  type        = string
  # No default — image IDs are region-specific and change with minor releases.
  # Example (eu01, 2024): "59838a89-51b1-4892-b57f-b3caf598ee2f"
}

variable "tls_mode" {
  description = "TLS termination strategy. 'none': no TLS, server exposed directly on host port 8008 (mapped to its container port 4000) via NLB TCP passthrough. 'acme': nginx on VM terminates TLS with a Let's Encrypt cert provisioned by certbot (HTTP-01 challenge). 'alb': Stackit Application Load Balancer terminates TLS using a certificate provided via tls_certificate_pem/tls_private_key_pem — forwarded to the VM nginx proxy → server."
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "acme", "alb"], var.tls_mode)
    error_message = "tls_mode must be 'none', 'acme', or 'alb'."
  }
}

variable "acme_email" {
  description = "Email address for Let's Encrypt ACME account registration. Required when tls_mode = 'acme'. Used for certificate expiry notifications."
  type        = string
  default     = ""
}

variable "acme_staging" {
  description = "When true, passes --test-cert to certbot (Let's Encrypt staging). Staging certs are not trusted by browsers but have no rate limits — use for initial testing. Switch to false for production certs. Only relevant when tls_mode = 'acme'."
  type        = bool
  default     = false
}

variable "tls_certificate_pem" {
  description = "PEM-encoded TLS certificate (fullchain) for the Nebu domain. Required when tls_mode = 'alb'. Obtain externally (e.g. via certbot with DNS-01 challenge against your domain hoster). Example: file('/etc/letsencrypt/live/chat.example.com/fullchain.pem')"
  type        = string
  sensitive   = true
  default     = ""
}

variable "tls_private_key_pem" {
  description = "PEM-encoded TLS private key for the Nebu domain. Required when tls_mode = 'alb'. Must match the public key in tls_certificate_pem. Example: file('/etc/letsencrypt/live/chat.example.com/privkey.pem')"
  type        = string
  sensitive   = true
  default     = ""
}

# ── Client-IP trust (ADR-033 TP1-TP14, follow-ups ap1) ────────────────────────
# Nebu keys every per-IP rate limit on the resolved client address. It honours
# X-Forwarded-For ONLY from peers listed in NEBU_TRUSTED_PROXY_CIDRS. The templates make the VM
# nginx the single trusted hop: nginx overwrites X-Forwarded-For with exactly one address
# ($remote_addr), so a client-written header can never choose its bucket.

variable "compose_subnet" {
  description = "Subnet of the Docker Compose default network on the VM (tls_mode = 'acme' or 'alb'). Pinned so the trusted proxy address is known at render time: the gateway (.1) is the peer address of host nginx (acme), .10 is the fixed address of the nginx proxy container (alb). The upper half is Docker's dynamic address pool (ip_range), so the static addresses can never be handed out. Must not overlap network_cidr (checked by a precondition) or any other route on the VM."
  type        = string
  default     = "172.30.0.0/24"

  validation {
    # <= /27 keeps the static addresses (.1 gateway, .10 proxy) in the lower half; the dynamic pool
    # (ip_range) is the upper half of the subnet.
    condition     = can(cidrnetmask(var.compose_subnet)) && try(tonumber(split("/", var.compose_subnet)[1]) >= 16 && tonumber(split("/", var.compose_subnet)[1]) <= 27, false)
    error_message = "compose_subnet must be an IPv4 CIDR with a prefix between /16 and /27 (e.g. '172.30.0.0/24')."
  }
}

variable "trusted_proxy_cidrs" {
  description = "Override for NEBU_TRUSTED_PROXY_CIDRS (comma-separated CIDRs, no spaces). Empty (default) = derived: acme -> <compose gateway>/32, alb -> <proxy container address>/32, none -> unset (no trusted proxy; every client is its own peer). A non-empty value REPLACES the derived value and applies to every tls_mode. ONLY list a hop that APPENDS or overwrites the client address; never an LB that merely forwards a client-written X-Forwarded-For (a client could then choose its own rate-limit bucket), and never a network from which untrusted clients can open connections to the server."
  type        = string
  default     = ""

  validation {
    # Comma-separated list of valid CIDRs, no whitespace. Broad ranges are refused: IPv4 prefix >= /16,
    # IPv6 >= /48 (so 0.0.0.0/0, ::/0 and whole /8s can never be trusted). try() turns a malformed
    # entry (no '/', non-numeric prefix) into false instead of an error.
    condition = var.trusted_proxy_cidrs == "" || alltrue([
      for c in split(",", var.trusted_proxy_cidrs) : try(
        can(cidrhost(c, 0)) && tonumber(split("/", c)[1]) >= (strcontains(c, ":") ? 48 : 16),
        false
      )
    ])
    error_message = "trusted_proxy_cidrs must be a comma-separated list of valid CIDRs without whitespace, each narrow: IPv4 prefix /16 or longer, IPv6 /48 or longer (0.0.0.0/0, ::/0 and broad ranges are refused). Use /32 for single proxies."
  }
}

variable "lb_real_ip_cidrs" {
  description = "Exact (/32) address(es) of the Stackit ALB hop(s) in front of the VM nginx (tls_mode = 'alb' only; must lie inside network_cidr). When non-empty, the :8081 nginx listener (the ONLY one the ALB's https-443 listener targets) renders set_real_ip_from for each entry plus real_ip_header X-Forwarded-For / real_ip_recursive on, so NGINX resolves the real client (right-most address that is not a listed hop) and forwards exactly that one address to Nebu. Empty (default) = nginx sees only the LB address, all clients share one rate-limit bucket (safe against spoofing, NOT safe for availability: one source can lock all users out of login; do NOT enable oauth_enabled in this state, `tofu plan` warns). ONLY list hops that APPEND the client address to X-Forwarded-For; an LB that merely forwards a client-written header lets a client choose its own address. Not applicable to TCP-mode LBs (acme / none): they cannot carry X-Forwarded-For (PROXY protocol is follow-up ap3)."
  type        = list(string)
  default     = []

  validation {
    # Valid CIDR, never a default route or a broad range: IPv4 prefix >= /16, IPv6 >= /48. That a
    # hop lies inside network_cidr is a cross-variable check (precondition in server.tf).
    condition = alltrue([
      for c in var.lb_real_ip_cidrs : try(
        can(cidrhost(c, 0)) && tonumber(split("/", c)[1]) >= (strcontains(c, ":") ? 48 : 16),
        false
      )
    ])
    error_message = "Every lb_real_ip_cidrs entry must be a valid, narrow CIDR (IPv4 prefix /16 or longer, IPv6 /48 or longer; 0.0.0.0/0 and ::/0 are refused). List the exact LB address(es) as /32."
  }
}

# ── PostgresFlex sizing variables ─────────────────────────────────────────────

variable "postgres_replicas" {
  description = "Number of PostgresFlex replicas. Use 1 for dev/testing. Use 3 for production HA."
  type        = number
  default     = 1
}

variable "postgres_cpu" {
  description = "CPU cores for the PostgresFlex instance flavor. Available Stackit flavors: 2/4, 2/16, 4/8, 4/32, 8/16, 16/32, 16/128 (CPU/RAM GB)."
  type        = number
  default     = 2
}

variable "postgres_ram" {
  description = "RAM in GB for the PostgresFlex instance flavor."
  type        = number
  default     = 4
}

variable "postgres_storage_size" {
  description = "Storage size in GB for the PostgresFlex instance."
  type        = number
  default     = 20
}

# ── cloud-init / bootstrap variables ─────────────────────────────────────────

variable "internal_secret" {
  description = "Shared PSK used for server node registration (see ADR-008). Injected into .secrets/internal_secret at first boot."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.internal_secret) >= 32
    error_message = "internal_secret must be at least 32 characters (the server refuses to boot with a shorter root secret, ADR-033 section 7). Use 'openssl rand -hex 32' to generate."
  }
}

variable "pii_encryption_key" {
  description = "32-byte AES key for PII field encryption in the Elixir server (NEBU_PII_ENCRYPTION_KEY). Must be exactly 64 hex characters. Generate with: openssl rand -hex 32"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.pii_encryption_key) == 64 && can(regex("^[0-9a-f]+$", var.pii_encryption_key))
    error_message = "pii_encryption_key must be exactly 64 lowercase hex characters. Use 'openssl rand -hex 32' to generate."
  }
}

variable "oidc_client_secret" {
  description = "Optional. When oidc_mode = 'dex': required — embedded into Dex staticClients config. When oidc_mode = 'external': omit to let Nebu read OIDC config from the database. Minimum 16 characters when set."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.oidc_client_secret == null || length(var.oidc_client_secret) >= 16
    error_message = "oidc_client_secret must be at least 16 characters when set."
  }

  validation {
    condition     = var.oidc_client_secret == null || (!strcontains(var.oidc_client_secret, "\"") && !strcontains(var.oidc_client_secret, "\\"))
    error_message = "oidc_client_secret must not contain double-quote or backslash characters (YAML interpolation constraint)."
  }
}

variable "oidc_client_id" {
  description = "Optional. When oidc_mode = 'dex': required — embedded into Dex staticClients config. When oidc_mode = 'external': omit to let Nebu read OIDC config from the database. Minimum 8 characters when set."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.oidc_client_id == null || length(var.oidc_client_id) >= 8
    error_message = "oidc_client_id must be at least 8 characters when set."
  }

  validation {
    condition     = var.oidc_client_id == null || (!strcontains(var.oidc_client_id, "\"") && !strcontains(var.oidc_client_id, "\\"))
    error_message = "oidc_client_id must not contain double-quote or backslash characters (YAML interpolation constraint)."
  }
}

variable "oidc_issuer" {
  description = "OIDC issuer URL. Required when oidc_mode = 'external' (e.g. 'https://auth.example.com/realms/nebu'). When oidc_mode = 'dex', this value is ignored — the issuer is automatically set to 'http://<server_name>:5556/dex'. Server reaches Dex via Docker hairpin NAT through the VM's public IP (standard Linux SNAT/masquerade)."
  type        = string
  default     = "" # Empty default enables `tofu validate` without providing a value
}

variable "oidc_audience" {
  description = "Expected 'aud' claim in OIDC Bearer tokens. Leave empty to default to oidc_client_id (correct for Dex and most single-client setups). Set explicitly when your IdP issues access tokens with a separate audience (e.g. Keycloak with resource servers)."
  type        = string
  default     = "" # Empty = use oidc_client_id as audience
}

variable "oidc_mode" {
  description = "OIDC deployment profile. 'dex': deploy Dex as a sidecar (static config, no database — for test/demo environments). 'external': no bundled IdP; operator must provide oidc_issuer and oidc_client_secret (for production with a managed OIDC provider)."
  type        = string
  default     = "external"

  validation {
    condition     = contains(["dex", "external"], var.oidc_mode)
    error_message = "oidc_mode must be 'dex' or 'external'."
  }
}

variable "dex_allowed_cidr" {
  description = "CIDR block allowed to reach Dex on port 5556 (only used when oidc_mode = 'dex'). Restrict to your test network or developer IP range. Default '0.0.0.0/0' is intentionally permissive for demo setups — always restrict in shared environments."
  type        = string
  default     = "0.0.0.0/0"

  validation {
    condition     = can(cidrnetmask(var.dex_allowed_cidr))
    error_message = "dex_allowed_cidr must be a valid CIDR block (e.g. '10.0.0.0/8' or '203.0.113.1/32')."
  }
}

variable "dex_static_password_hash" {
  description = "bcrypt hash for the Dex static user (operator@example.com). Required when oidc_mode = 'dex'. Generate with: htpasswd -bnBC 12 '' 'yourpassword' | tr -d ':' | sed 's/$2y/$2a/'. This value is written to dex/config.yaml on the VM (mode 0600)."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.dex_static_password_hash == null || startswith(var.dex_static_password_hash, "$2a$") || startswith(var.dex_static_password_hash, "$2b$") || startswith(var.dex_static_password_hash, "$2y$")
    error_message = "dex_static_password_hash must be a bcrypt hash starting with '$2a$', '$2b$', or '$2y$' (all are equivalent bcrypt variants)."
  }
}

variable "dex_user1_password_hash" {
  description = "bcrypt hash for the first static demo user (alice@example.com). Required when oidc_mode = 'dex'. Generate with: htpasswd -bnBC 12 '' 'yourpassword' | tr -d ':' | sed 's/$2y/$2a/'."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.dex_user1_password_hash == null || startswith(var.dex_user1_password_hash, "$2a$") || startswith(var.dex_user1_password_hash, "$2b$") || startswith(var.dex_user1_password_hash, "$2y$")
    error_message = "dex_user1_password_hash must be a bcrypt hash starting with '$2a$', '$2b$', or '$2y$'."
  }
}

variable "dex_user2_password_hash" {
  description = "bcrypt hash for the second static demo user (bob@example.com). Required when oidc_mode = 'dex'. Generate with: htpasswd -bnBC 12 '' 'yourpassword' | tr -d ':' | sed 's/$2y/$2a/'."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.dex_user2_password_hash == null || startswith(var.dex_user2_password_hash, "$2a$") || startswith(var.dex_user2_password_hash, "$2b$") || startswith(var.dex_user2_password_hash, "$2y$")
    error_message = "dex_user2_password_hash must be a bcrypt hash starting with '$2a$', '$2b$', or '$2y$'."
  }
}

variable "dex_compliance_password_hash" {
  description = "bcrypt hash for the static compliance officer user (compliance@example.com). Required when oidc_mode = 'dex'. Generate with: htpasswd -bnBC 12 '' 'yourpassword' | tr -d ':' | sed 's/$2y/$2a/'."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.dex_compliance_password_hash == null || startswith(var.dex_compliance_password_hash, "$2a$") || startswith(var.dex_compliance_password_hash, "$2b$") || startswith(var.dex_compliance_password_hash, "$2y$")
    error_message = "dex_compliance_password_hash must be a bcrypt hash starting with '$2a$', '$2b$', or '$2y$'."
  }
}

variable "server_name" {
  description = "Public server name / domain for the Nebu instance (e.g. 'chat.example.com'). Used as NEBU_SERVER_NAME inside containers."
  type        = string
}

variable "nebu_version" {
  description = "Nebu container image tag to deploy. Must be a specific semver tag (e.g. '1.0.0'). Never use 'latest' in production."
  type        = string
  default     = ""

  validation {
    condition     = var.nebu_version != "latest"
    error_message = "Use a specific version tag in production. Set nebu_version to a semver tag like '1.0.0'."
  }
}

variable "image_registry" {
  description = "Container image registry prefix (e.g. 'registry.gitlab.com/myorg/open-chat'). go-removal-cleanup: server is the single application image — pulled as <image_registry>/nebu-server:<nebu_version>."
  type        = string
}

variable "dns_mode" {
  description = "DNS record creation mode. 'default': OpenTofu creates DNS records in the cloud provider's DNS service (Route 53 for AWS, Stackit DNS for Stackit). 'external': No DNS resources are created; the operator registers the ALB hostname/IP in their own DNS server. The 'dns_name' output shows what to register. Default is 'external' to prevent accidental DNS changes on existing deployments."
  type        = string
  default     = "external"

  validation {
    condition     = contains(["default", "external"], var.dns_mode)
    error_message = "dns_mode must be 'default' or 'external'."
  }
}

variable "dex_subdomain_enabled" {
  description = "When true and dns_mode = 'default', creates an additional DNS record for 'dex.<server_name>' pointing to the same floating IP. Intended for future host-based routing where Dex is accessible via a subdomain instead of a port number. Only meaningful when dns_mode = 'default'."
  type        = bool
  default     = false

  validation {
    condition     = !var.dex_subdomain_enabled || var.dns_mode == "default"
    error_message = "dex_subdomain_enabled = true requires dns_mode = 'default' — DNS records cannot be created in external mode."
  }
}

variable "dns_contact_email" {
  description = "Contact email for the Stackit DNS zone (optional, recommended for production). If empty, the provider omits the contact_email field from the zone resource."
  type        = string
  default     = ""
}

# ── Logging variables ─────────────────────────────────────────────────────────

variable "enable_logs" {
  description = "When true, creates a Stackit Logs instance and installs Fluent Bit on the VM to forward nebu.service journal logs to it."
  type        = bool
  default     = false
}

variable "logs_retention_days" {
  description = "Log retention in days for the Stackit Logs instance."
  type        = number
  default     = 7
}

variable "enable_element_web" {
  description = "When true, deploys the Element Web Matrix client as a Docker service and configures nginx to serve it at the root path (/). Matrix API paths (/_matrix/, /.well-known/matrix/, /admin/) continue to route to server. Requires tls_mode = 'acme' or 'alb': without nginx, Element runs on port 7070 while server is on port 8008 — different origins cause CORS preflight failures."
  type        = bool
  default     = false
}

