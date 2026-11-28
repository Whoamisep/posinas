# PosiNAS

Servidor pessoal self-hosted em **Arch Linux**, com serviços em **Docker Compose**, rede Gigabit local, DNS próprio e uma rotina de **backup automatizado em Bash**. Concentra meu repositório de ferramentas, ISOs, programas e scripts, e dá suporte aos meus projetos de estudo e trabalho.

> Uso pessoal, apenas em rede local. O acesso remoto é feito por VPN (Tailscale), sem nenhuma porta exposta à internet.

## Screenshots

| Homepage (dashboard) | Cockpit (administração) | Samba acessado pelo Windows |
|---|---|---|
| ![Homepage](docs/img/dashboard_posinas.png) | ![Cockpit](docs/img/cockpit.png) | ![Samba no Windows](docs/img/samba_windows.png) |

## Arquitetura

```mermaid
flowchart LR
    PC["Cliente na LAN"] -->|"consulta *.posinas.lab"| DNS["AdGuard Home<br/>(DNS + DNS Rewrites)"]
    PC -->|"HTTP :80"| NGX["Nginx<br/>(proxy reverso)"]
    VPN["Tailscale (VPN)"] -.->|"acesso remoto"| NGX
    NGX --> FB["FileBrowser"]
    NGX --> KV["Kavita"]
    NGX --> WP["WordPress + MariaDB"]
    HP["Homepage<br/>(dashboard)"] -.->|"status"| FB
    BS["BookStack + MariaDB"]
    PC -->|"SMB"| SMB["Samba"]
    SMB --> DISCO[("Disco interno EXT4")]
    DISCO -->|"backup diário"| HD[("HD externo")]
```

## Hardware

Roda em um equipamento Positivo C4128A-15 reaproveitado como servidor, com recursos modestos.

| Componente | Especificação |
|---|---|
| CPU / RAM | 2 núcleos / 3,6 GiB |
| Sistema (`/`) | eMMC de 128 GB, ext4 |
| Armazenamento (`/mnt/armazenamento`) | HDD Toshiba de 500 GB, ext4 |
| Backup (`/mnt/hd_externo`) | HD Toshiba de 1 TB, NTFS |
| Rede | Gigabit via adaptador USB-to-RJ45 |

Com os 9 containers no ar, o consumo fica em torno de 5% de CPU e 2 GiB de RAM.

## Serviços

| Serviço      | Container / porta                       | Subdomínio          | Função                                         |
| ------------ | --------------------------------------- | ------------------- | ---------------------------------------------- |
| Homepage     | `homepage` (3000)                       | n/a                 | Dashboard de monitoramento e atalhos           |
| BookStack    | `bookstack` (8085) + `bookstack_db`     | n/a                 | Wiki interna e base de conhecimento            |
| FileBrowser  | `filebrowser` (8082)                    | `drive.posinas.lab` | Gestor web dos discos                          |
| Kavita       | `kavita`                                | `manga.posinas.lab` | Leitura digital (.cbz, .cbr, PDF)              |
| WordPress    | `wordpress_app` (8086) + `wordpress_db` | `site.posinas.lab`  | Ambiente web de desenvolvimento                |
| AdGuard Home | `adguardhome`                           | `dns.posinas.lab`   | DNS local, bloqueio de anúncios e DNS Rewrites |
| Nginx        | `reverse_proxy` (80)                    | n/a                 | Proxy reverso para os subdomínios              |

São 7 serviços em 9 containers. Rodam direto no host, fora do Docker: **Samba** (compartilhamento), **Tailscale** (VPN) e **Cockpit** (porta 9090), que cuida da administração do sistema: terminal web, monitoramento, armazenamento, logs, usuários e serviços.

## Rede e armazenamento

- **Rede:** switch Gigabit unmanaged (TP-Link LS1008G), cabos CAT6 e adaptador USB-to-RJ45, com transferências reais de 90 a 120 MB/s na LAN.
- **DNS:** o AdGuard Home resolve todos os subdomínios `.posinas.lab` por DNS Rewrites; o Nginx roteia cada um para o container certo.
- **Acesso remoto:** Tailscale (VPN).
- **Armazenamento:** disco interno em EXT4 (`/mnt/armazenamento`) e HD externo de backup (~1 TB, NTFS via `ntfs3`, montado pelo `fstab`).
- **Compartilhamento:** Samba, acessível pelo Explorador de Arquivos do Windows. A configuração (`smb.conf`) não é versionada por conter dados pessoais e segue a documentação oficial do Samba.

## Backup automatizado

[`scripts/posi-backup.sh`](scripts/posi-backup.sh) roda todo dia às 3h, pelo cron do root:

```
0 3 * * * /home/mestre/scripts/posi-backup.sh >> /var/log/posi-backup.log 2>&1
```

O que ele faz:

1. Verifica se o HD externo está montado e se a origem não está vazia, para nunca espelhar o "nada" por cima do backup.
2. Faz dump dos bancos MariaDB (BookStack e WordPress) com `--single-transaction`, valida a integridade e comprime. As credenciais vêm das variáveis de ambiente dos containers, sem senha no código.
3. Compacta configurações e Docker Compose em `.tar.gz`.
4. Sincroniza o storage com `rsync`, guardando por 30 dias os arquivos apagados ou alterados (`--backup --backup-dir`).
5. Mantém os 7 snapshots mais recentes.
6. Trata erros por etapa, usa `flock` contra execuções simultâneas, devolve um código de saída fiel ao resultado e pode notificar via ntfy (`NTFY_URL`).

## Como usar os Composes

Cada serviço tem sua pasta em `services/`, com um `docker-compose.yml` e um `.env.example`:

```
cd services/bookstack
cp .env.example .env      # preencha os valores (senhas, URL, portas)
docker compose up -d
```

Os segredos ficam só no `.env`, que está no `.gitignore`. Se uma variável obrigatória faltar, o Compose avisa em vez de subir com valor vazio.

Em `services/nginx/conf.d/` e `services/adguard/` há **exemplos** (`*.example`) da configuração de roteamento e dos DNS Rewrites. Os arquivos reais não são versionados.

## Desafios e soluções

| Problema                                                | Causa                                                                             | Solução                                                                                 |
| ------------------------------------------------------- | --------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| `tar` falhava ao ler a configuração do AdGuard          | Containers criam arquivos de propriedade do root                                  | O script roda como root (auto-elevação com `sudo` e cron do root)                       |
| `rsync` reportava erro ao ajustar datas de pastas no HD | Limitação do NTFS no Linux                                                        | `--omit-dir-times`, `--no-perms --no-owner --no-group` e `--modify-window=2`            |
| `flock` falhava com "Permissão negada" no root          | `fs.protected_regular` impede o root de abrir arquivos de outro usuário em `/tmp` | Lockfile movido para `/run`                                                             |
| Backup dizia "sucesso" mesmo com dump vazio             | `>` cria o arquivo antes de saber se o comando funcionou                          | Dump em arquivo temporário, verificação do código de saída e do rodapé "Dump completed" |
| `rsync --delete` não protege contra remoção acidental   | Espelho apenas propaga o estado atual                                             | `--backup --backup-dir` com histórico de 30 dias e checagem de origem vazia             |

## Segurança

- Sem portas expostas à internet; acesso remoto só por Tailscale.
- Segredos fora do repositório (`.env`, `AdGuardHome.yaml` e dumps no `.gitignore`).
- O Homepage monta `/var/run/docker.sock` com `:ro`, mas isso **não impede chamadas de escrita à API do Docker**: na prática, é um acesso amplo ao daemon. Só é aceitável porque o ambiente é uma LAN pessoal. Trocar por um `docker-socket-proxy` está nos próximos passos.
- Tráfego interno em HTTP; o acesso remoto é protegido pelo túnel do Tailscale.

## Próximos passos

- [ ] Teste periódico de restore dos dumps e documentação do procedimento
- [ ] Trocar o acesso direto do Homepage ao `docker.sock` por um `docker-socket-proxy` (somente leitura de fato)
- [ ] Cópia fora do local (restic + Backblaze B2) para os dados mais importantes
- [ ] Fixar versões das imagens Docker (hoje `latest`)
- [ ] Rotação dos logs (logrotate)
- [ ] HTTPS interno com certificado local

## Estrutura do repositório

Veja [`estrutura.txt`](estrutura.txt).

## Stack

Linux (Arch) · Docker · Docker Compose · Nginx · AdGuard Home · Samba · MariaDB · Tailscale · Cockpit · Homepage · BookStack · Bash · cron · rsync
