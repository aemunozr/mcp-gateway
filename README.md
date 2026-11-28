# mcp-gateway

Instalador único (`install_mcp_gateway_v2.sh`) que levanta en una VM Linux un Docker MCP Gateway con los MCP del SOC. Kiro se conecta a un solo endpoint: `http://<ip>:8811/mcp` con token Bearer.

Envuelve el instalador oficial de [aemunozr/mcp-malware-lab](https://github.com/aemunozr/mcp-malware-lab), fijado a un commit, y agrega Robin, Cisco Secure Access, GTI y Cisco Email. Las versiones fijadas están en `versions.lock`.

## Uso

```
sudo bash install_mcp_gateway_v2.sh -y all
sudo bash install_mcp_gateway_v2.sh --help
```

Si agregas credenciales después, ejecuta solo la fase `extras`:

```
sudo bash install_mcp_gateway_v2.sh extras
```

Para obtener la configuración del cliente: `sudo /opt/mcp/bin/mcp-client-config.sh`.

## Requisitos

- VM Linux con acceso root y salida a Internet.
- Credenciales, creadas por el usuario en `/opt/mcp/env/` (el script no las lee ni las imprime):

| Archivo | Variables | Para |
|---|---|---|
| `falcon.credentials` | `FALCON_CLIENT_ID`, `FALCON_CLIENT_SECRET`, `FALCON_BASE_URL` | CrowdStrike Falcon |
| `cisco.credentials` | `SECURE_ACCESS_API_KEY`, `SECURE_ACCESS_API_SECRET` | Cisco Secure Access |
| `palo.credentials` o `palo-firewalls.json` | `PANOS_HOST`, `PANOS_API_KEY` | Palo Alto (uno o varios firewalls) |
| `gti.credentials` | `VT_APIKEY` | Google Threat Intelligence |
| `cisco-email.env` | ver `.env.example` de Cisco Email | Cisco Secure Email |
