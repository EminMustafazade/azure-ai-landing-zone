# Hub and spoke.
#
#   hub   10.10.0.0/22   snet-gateway   -> APIM v2 outbound VNet integration
#   spoke 10.20.0.0/22   snet-pe        -> private endpoint of Azure OpenAI
#
# The only path to the model is: client -> APIM (public, keyed, rate limited)
# -> hub -> peering -> private endpoint -> Azure OpenAI (public access disabled).

resource "azurerm_virtual_network" "hub" {
  name                = "vnet-${local.name}-hub"
  location            = azurerm_resource_group.ai.location
  resource_group_name = azurerm_resource_group.ai.name
  address_space       = [var.hub_address_space]
  tags                = var.tags
}

resource "azurerm_virtual_network" "spoke" {
  name                = "vnet-${local.name}-ai"
  location            = azurerm_resource_group.ai.location
  resource_group_name = azurerm_resource_group.ai.name
  address_space       = [var.spoke_address_space]
  tags                = var.tags
}

# APIM Standard v2 outbound VNet integration needs a delegated subnet (/27 or larger).
resource "azurerm_subnet" "gateway" {
  name                 = "snet-gateway"
  resource_group_name  = azurerm_resource_group.ai.name
  virtual_network_name = azurerm_virtual_network.hub.name
  address_prefixes     = [cidrsubnet(var.hub_address_space, 5, 0)] # /27

  delegation {
    name = "apim-v2"
    service_delegation {
      name    = "Microsoft.Web/serverFarms"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

resource "azurerm_subnet" "private_endpoints" {
  name                              = "snet-pe"
  resource_group_name               = azurerm_resource_group.ai.name
  virtual_network_name              = azurerm_virtual_network.spoke.name
  address_prefixes                  = [cidrsubnet(var.spoke_address_space, 2, 0)] # /24
  private_endpoint_network_policies = "Enabled"                                   # make the NSG below apply to PE traffic
}

resource "azurerm_virtual_network_peering" "hub_to_spoke" {
  name                         = "hub-to-ai"
  resource_group_name          = azurerm_resource_group.ai.name
  virtual_network_name         = azurerm_virtual_network.hub.name
  remote_virtual_network_id    = azurerm_virtual_network.spoke.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
}

resource "azurerm_virtual_network_peering" "spoke_to_hub" {
  name                         = "ai-to-hub"
  resource_group_name          = azurerm_resource_group.ai.name
  virtual_network_name         = azurerm_virtual_network.spoke.name
  remote_virtual_network_id    = azurerm_virtual_network.hub.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
}

# ---------------------------------------------------------------------------
# NSGs
# ---------------------------------------------------------------------------
resource "azurerm_network_security_group" "gateway" {
  name                = "nsg-${local.name}-gateway"
  location            = azurerm_resource_group.ai.location
  resource_group_name = azurerm_resource_group.ai.name
  tags                = var.tags
}

resource "azurerm_subnet_network_security_group_association" "gateway" {
  subnet_id                 = azurerm_subnet.gateway.id
  network_security_group_id = azurerm_network_security_group.gateway.id
}

# Only the gateway subnet may reach the model's private endpoint, and only on 443.
resource "azurerm_network_security_group" "private_endpoints" {
  name                = "nsg-${local.name}-pe"
  location            = azurerm_resource_group.ai.location
  resource_group_name = azurerm_resource_group.ai.name
  tags                = var.tags

  security_rule {
    name                       = "allow-gateway-https"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefixes    = azurerm_subnet.gateway.address_prefixes
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "deny-all-other-inbound"
    priority                   = 4000
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "private_endpoints" {
  subnet_id                 = azurerm_subnet.private_endpoints.id
  network_security_group_id = azurerm_network_security_group.private_endpoints.id
}

# ---------------------------------------------------------------------------
# Private DNS: the OpenAI hostname must resolve to the private endpoint IP
# from the hub, where the gateway's outbound traffic originates.
# ---------------------------------------------------------------------------
resource "azurerm_private_dns_zone" "openai" {
  name                = "privatelink.openai.azure.com"
  resource_group_name = azurerm_resource_group.ai.name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "openai" {
  for_each = {
    hub   = azurerm_virtual_network.hub.id
    spoke = azurerm_virtual_network.spoke.id
  }

  name                  = "link-${each.key}"
  resource_group_name   = azurerm_resource_group.ai.name
  private_dns_zone_name = azurerm_private_dns_zone.openai.name
  virtual_network_id    = each.value
  registration_enabled  = false
  tags                  = var.tags
}
