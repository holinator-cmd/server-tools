# server-tools

Univerzální napojení self-hosted projektu na GitHub s automatickým nasazením.
Neobsahuje žádné klíče ani kód aplikací.

## Použití (na serveru projektu, jednorázově)

```
bash <(curl -fsSL https://raw.githubusercontent.com/holinator-cmd/server-tools/main/setup-github.sh) VLASTNIK/REPO /cesta/k/aplikaci
```

Předpoklad: v (soukromém) repu projektu už je nastavení – `.gitignore` (whitelist),
`deploy/project.conf`, `deploy/server-deploy.sh`, `.github/workflows/deploy.yml`.

`server-deploy.sh` je předloha nasazovacího skriptu (kopíruje se do `deploy/` každého projektu).
