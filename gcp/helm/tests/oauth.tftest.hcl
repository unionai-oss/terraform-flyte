# OAuth (oauth.tf): oauth2-proxy, signing in with the Google OAuth client whose ID the infra root passes on and whose
# secret is this root's variable.

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "random" {}
mock_provider "time" {}

# The infra root's outputs for a public deployment (checks.sh keeps the keys equal to infra/outputs.tf, and
# infra/tests/contract.tftest.hcl the values). Null values are dropped, as state drops them: Terraform does not store
# a root output whose value is null, so the helm root never sees one.
override_data {
  target = data.terraform_remote_state.infra
  values = {
    outputs = { for k, v in jsondecode(file("tests/fixtures/public.json")) : k => v if v != null }
  }
}

# result is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_password.cookie_secret
  override_during = plan
  values          = { result = join("", ["cookie", "secret"]) }
}

# Secrets are never in a fixture: the scenarios with Tailscale or OAuth require them, and they are set with TF_VAR_ in
# real use.
variables {
  oauth_client_secret           = join("", ["placeholder"])
  tailscale_oauth_client_secret = join("", ["placeholder"])
}

run "off_by_default_on_the_tailnet" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = { for k, v in jsondecode(file("tests/fixtures/tailscale.json")) : k => v if v != null }
    }
  }

  assert {
    condition     = !local.oauth && !local.traefik
    error_message = "tailscale without enable_oauth has no OAuth and no Traefik"
  }

  assert {
    condition     = length(helm_release.oauth2_proxy) == 0 && length(random_password.cookie_secret) == 0
    error_message = "no oauth2-proxy"
  }

  assert {
    condition     = !contains(keys(yamldecode(helm_release.flyte.values[0])["flyte-core-components"].runs), "authMetadata") && !contains(keys(yamldecode(helm_release.flyte.values[0]).console), "env") && length(kubernetes_ingress_v1.flyte_discovery) == 0
    error_message = "no auth metadata, sign-out override or discovery Ingress without OAuth"
  }
}

# Every check on these inputs shares one plan: each run block re-plans the whole root against the mocks.
run "public_oauth" {
  command = plan

  assert {
    condition     = random_password.cookie_secret[0].length == 32 && random_password.cookie_secret[0].special == false
    error_message = "the cookie secret is 32 characters"
  }

  assert {
    condition = (
      toset([for s in helm_release.oauth2_proxy[0].set_sensitive : s.name]) == toset(["config.clientSecret", "config.cookieSecret"]) &&
      [for s in helm_release.oauth2_proxy[0].set_sensitive : s.value if s.name == "config.cookieSecret"][0] == random_password.cookie_secret[0].result &&
      [for s in helm_release.oauth2_proxy[0].set_sensitive : s.value if s.name == "config.clientSecret"][0] == var.oauth_client_secret
    )
    error_message = "the cookie secret and the Google client secret reach oauth2-proxy only through set_sensitive"
  }

  assert {
    condition     = helm_release.oauth2_proxy[0].chart == "oauth2-proxy" && helm_release.oauth2_proxy[0].version == "10.7.1" && helm_release.oauth2_proxy[0].namespace == "oauth2-proxy"
    error_message = "oauth2-proxy 10.7.1 in its own namespace"
  }

  assert {
    condition = (
      yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs.provider == "oidc" &&
      yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["set-xauthrequest"] == true &&
      yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["skip-jwt-bearer-tokens"] == true &&
      yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["reverse-proxy"] == true &&
      yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["cookie-secure"] == true &&
      yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["redirect-url"] == "https://flyte.example.com/oauth2/callback"
    )
    error_message = "oauth2-proxy arguments"
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["redirect-url"] == local.infra.oauth_callback_url
    error_message = "oauth2-proxy redirects to the callback URL the OAuth client has to have registered"
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["oidc-issuer-url"] == local.infra.oauth_issuer_url && local.infra.oauth_issuer_url == "https://accounts.google.com"
    error_message = "the issuer is Google's"
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).config.clientID == local.infra.oauth_client_id
    error_message = "oauth2-proxy signs in with the Google OAuth client's ID"
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).config.emailDomains == ["example.com"] && yamldecode(helm_release.oauth2_proxy[0].values[0]).config.upstreams == ["static://202"]
    error_message = "allowed domains and the static upstream"
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).ingress.path == "/oauth2" && yamldecode(helm_release.oauth2_proxy[0].values[0]).ingress.className == "traefik" && yamldecode(helm_release.oauth2_proxy[0].values[0]).ingress.hosts == ["flyte.example.com"]
    error_message = "oauth2-proxy is served under /oauth2 on the public host"
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs["api-route"] == "^/flyteidl2\\.,^/flyte-mcp"
    error_message = "API paths get 401, not a sign-in redirect"
  }

  # Google's ID tokens carry the OAuth client's ID as aud, which is what oauth2-proxy checks by default.
  assert {
    condition     = !contains(keys(yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs), "oidc-audience-claim") && !contains(keys(yamldecode(helm_release.oauth2_proxy[0].values[0]).extraArgs), "oidc-extra-audience")
    error_message = "no extra audience settings"
  }

  # Nothing on Google signs the SDK in: Flyte advertises no sign-in, and the console sign-out goes through oauth2-proxy.
  assert {
    condition     = !contains(keys(yamldecode(helm_release.flyte.values[0])["flyte-core-components"].runs), "authMetadata")
    error_message = "no runs.authMetadata: Google has no public PKCE client for the SDK (README: Not covered)"
  }

  assert {
    condition = (
      yamldecode(helm_release.flyte.values[0]).console.env == [{ name = "OIDC_LOGOUT_URL", value = "/oauth2/sign_out" }, { name = "LOGOUT_CLEAR_COOKIES", value = "" }]
    )
    error_message = "console sign-out goes through oauth2-proxy"
  }
}

run "secret_required_when_infra_enables_oauth" {
  command = plan

  variables {
    oauth_client_secret = null
  }

  expect_failures = [var.oauth_client_secret]
}

run "no_secret_needed_without_oauth" {
  command = plan

  variables {
    oauth_client_secret = null
  }

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = { for k, v in jsondecode(file("tests/fixtures/tailscale.json")) : k => v if v != null }
    }
  }

  assert {
    condition     = length(helm_release.oauth2_proxy) == 0
    error_message = "OAuth is off in this fixture, so the secret is not required"
  }
}

run "individual_emails" {
  command = plan

  override_data {
    target = data.terraform_remote_state.infra
    values = {
      outputs = { for k, v in merge(jsondecode(file("tests/fixtures/public.json")), { oauth = { allowed_email_domains = [], allowed_emails = ["alice@example.com"] } }) : k => v if v != null }
    }
  }

  assert {
    condition     = yamldecode(helm_release.oauth2_proxy[0].values[0]).authenticatedEmailsFile.enabled && yamldecode(helm_release.oauth2_proxy[0].values[0]).authenticatedEmailsFile.restricted_access == "alice@example.com"
    error_message = "addresses are rendered into the authenticated emails file"
  }
}
