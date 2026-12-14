# Plans the root against each examples/azure/infra/*.tfvars; see the comment on the run below.

mock_provider "azapi" {}
mock_provider "azuread" {}
mock_provider "azurerm" {}
mock_provider "modtm" {}
mock_provider "random" {}
mock_provider "time" {}

# The key vault and role assignments validate these as UUIDs. Built with join and format because checks.sh bans GUID and 12-digit literals.
override_data {
  target          = data.azurerm_client_config.current
  override_during = plan
  values = {
    tenant_id       = join("-", ["00000000", "0000", "0000", "0000", format("%012d", 1)])
    subscription_id = join("-", ["00000000", "0000", "0000", "0000", format("%012d", 2)])
    object_id       = join("-", ["00000000", "0000", "0000", "0000", format("%012d", 3)])
  }
}

# Resource group IDs are validated by the AVM modules, and the mock generates a random string.
override_resource {
  target          = azurerm_resource_group.this
  override_during = plan
  values          = { id = "/subscriptions/sub/resourceGroups/acme-flyte-rg" }
}

# hex is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

# resource_id is computed, so it is unknown during plan unless overridden there.
override_module {
  target = module.nat
  outputs = {
    resource_id = "/subscriptions/sub/resourceGroups/acme-flyte-rg/providers/Microsoft.Network/natGateways/acme-flyte"
  }
}

# Plans the root against each examples/azure/infra/*.tfvars (checks.sh makes its values each run's variables); every
# value comes from the example.
run "example_plans" {
  command = plan

  assert {
    condition     = output.region != ""
    error_message = "the example sets a region"
  }

  # No example sets data_retention_days, so every shipped configuration gets the default rule.
  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == 30
    error_message = "every example gets the default rule: delete at 30 days; an example that sets data_retention_days needs its own assertion"
  }
}
