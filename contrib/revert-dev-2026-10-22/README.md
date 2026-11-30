# Revenir de la build develop publiée par erreur en 2026-10-22-r1 vers 2026-11-18-r1

## Le problème

Le 22 octobre 2026, l'image publiée sous les tags `latest`, `beta` et `2026-10-22-r1` a été construite depuis
la branche `develop` au lieu du tag de release (voir la discussion
[ZoeyVid/NPMplus#4041](https://github.com/ZoeyVid/NPMplus/discussions/4041)). La version affichée par cette
image est `2026-10-22-r1-4deba11-2.16.0`.

Beaucoup d'installations sont ensuite passées sur `:develop`, comme proposé dans la discussion, en attendant la
release suivante.

Au démarrage, cette build a appliqué 19 migrations de base de données qui n'existent pas dans les releases.
Elle a aussi modifié quelques fichiers de `/data`. Les releases suivantes, comme 2026-11-18-r1, refusent alors
de démarrer : knex trouve dans la table `migrations` des migrations qu'il ne connaît pas. NPMplus ne sait pas
défaire ces migrations, car toutes leurs fonctions `down` lèvent une erreur.

### Versions prises en charge

| Version affichée (`/app/package.json`) | Cas |
|---|---|
| `2026-10-22-r1-4deba11-2.16.0` | restée sur l'image publiée par erreur |
| `ae6589f` | passée ensuite sur `:develop`, jusqu'au build du 20 novembre 2026 |

Ce build de `develop` a ajouté 9 migrations. Il a aussi supprimé de la table `migrations` les lignes de 5
migrations des releases, et converti toutes les dates en UTC. L'outil le ramène d'abord à l'état du 22 octobre,
dans la même transaction. Tout autre build de `develop` est refusé sans rien modifier.

## La solution : une image de transition

L'image construite depuis ce dossier est l'image officielle **2026-11-18-r1**, épinglée par digest, avec deux
ajouts :

1. **`npmplus-revert`**, lancé avant le démarrage normal. Il remet `/data` dans l'état qu'attend 2026-11-18-r1,
   puis l'image démarre exactement comme l'officielle.
2. **Une conversion unique des mots de passe.** La build develop réécrit chaque mot de passe en argon2id à la
   connexion, un format que 2026-11-18-r1 ne sait pas vérifier. L'image de transition accepte ce format une
   fois, puis enregistre de nouveau le mot de passe en bcrypt.

Une fois la migration faite et chaque compte connecté une fois, on repasse sur l'image officielle et on suit les
releases normalement.

### Garanties

- **Refus sans rien toucher** si l'état n'est pas exactement celui de la build develop du 22 octobre :
  migrations inconnues, schéma différent, base MySQL/MariaDB/PostgreSQL. Seul SQLite est pris en charge.
- **Simulation sur une copie d'abord.** Rien n'est modifié si elle échoue.
- **Sauvegarde** de la base et de chaque fichier modifié ou supprimé, dans `/data/npmplus-revert-backup-<date>/`.
- **Une seule transaction SQLite.** Avant le `COMMIT`, l'outil vérifie que le schéma obtenu est celui de
  2026-11-18-r1 : colonnes, types, valeurs par défaut, clés, index, texte exact des `CREATE TABLE`, et contenu
  de la table `migrations`. Au moindre écart, tout est annulé. Les fichiers ne sont modifiés qu'après ce
  `COMMIT`.
- **Idempotent.** Sur une base déjà revenue, l'outil ne fait rien. Il indique seulement les comptes qui ont
  encore un mot de passe au format develop.

## Ce que fait la migration inverse

| Changement fait par la build develop | Retour en 2026-11-18-r1 |
|---|---|
| 19 lignes ajoutées à `migrations` | supprimées, compteur remis à sa valeur |
| emplacements (*custom locations*) déplacés dans une table `npmplus_location` | remis dans `proxy_host.locations`, au format de l'interface 2026-11-18-r1 (ids 0, 1, 2…) ; table supprimée |
| `npmplus_proxy_host_access_list` avec `location_id` et `position` | une ligne par couple (hôte, liste), l'ordre revenant dans `npmplus_access_list_ids` |
| `npmplus_access_list_ids` supprimé | reconstruit |
| `meta` des hôtes et flux vidé dans des colonnes `npmplus_*` (mTLS, statut nginx) | remis dans `meta`, colonnes supprimées |
| `meta` des certificats vidé dans des colonnes (challenge DNS, fournisseur, identifiants, délai, réutilisation de clé) | remis dans `meta`, là où le renouvellement et l'installation des plugins certbot les lisent |
| 2FA déplacée dans des lignes `auth` `totp` et `backup_code` | remise dans le `meta` du mot de passe ; les codes de secours d'origine (bcrypt) sont conservés |
| colonnes `npmplus_spoof_host_header` et `npmplus_disable_uri_sanitisation` supprimées | recréées à `0`, soit le comportement qu'avait la build develop |
| `forward_port` à `0` au lieu de `NULL` | `NULL` (sinon : `server hôte:0`, ou socket PHP `php0`) |
| `NOT NULL`, valeurs par défaut, index `auth(user_id, type)`, colonne `npmplus_token_valid_after` | définitions de 2026-11-18-r1 |
| surnoms (`nickname`) vidés | recalculés à partir du nom, modifiables dans l'interface |
| gravatars nommés `<id>.<ext>`, avatars envoyés dans `/data/npmplus/avatar` | gravatars renommés en `sha256(email).<ext>` comme le fait 2026-11-18-r1 ; avatars envoyés remplacés par l'image par défaut |
| compteurs `AUTOINCREMENT` abaissés après des suppressions définitives | relevés au plus grand id cité dans le journal d'audit (2026-11-18-r1 ne réutilise jamais un id) |
| fichiers `keys-ec.json`, `keys-ed25519.json`, `tls/ech/config-ids.json`, `tls/ech/nginx.conf`, `nginx/default.conf`, `nginx/ip_ranges.conf`, `cert.pem`/`chain.pem` des certificats personnalisés, `*.conf.err` | supprimés (2026-11-18-r1 ne les utilise pas) |
| `env.sha512sum` resté identique, si bien que les configurations nginx ne sont pas régénérées | supprimé : 2026-11-18-r1 régénère toutes les configurations au démarrage |

### En plus, pour `ae6589f`

| Changement fait par `develop` ae6589f | Retour |
|---|---|
| dates converties en UTC (`20261025170922_utc_dates`) | remises à l'heure locale, celle qu'écrit 2026-11-18-r1 |
| 5 lignes de migrations des releases supprimées | recréées, à leurs id d'origine quand la séquence le permet |
| `roles` vidé au profit de `npmplus_is_admin` | `["admin"]` pour les administrateurs, colonne supprimée |
| `npmplus_disable_crowdsec_appsec`, `npmplus_disable_proxy_request_buffering` | anciens noms, mêmes valeurs (même sens) |
| buffering de réponse `on_*` / `off_*` / `ram_only_*` | `off_*` → désactivé ; `on_*` et `ram_only_*` → activé |
| authentification `global` d'un emplacement | méthode de l'hôte, ce que fait ae6589f au moment de générer la configuration |
| types d'emplacement `=`, `^~`, `~`, `~*` | `= `, `^~ `, `~ `, `~* ` (avec l'espace) |
| colonne `npmplus_dns_challenge` supprimée | recréée : challenge DNS si un fournisseur DNS est renseigné |
| colonne `user_permission.meta` | supprimée |

> **Gardez la même variable `TZ`.** Les dates sont remises à l'heure locale avec le fuseau du conteneur. Il doit
> être celui avec lequel NPMplus tournait sous `develop`, donc la même `TZ` dans le compose.

Deux réglages de `develop` n'ont pas d'équivalent en 2026-11-18-r1. Les approcher changerait le trafic, donc
l'outil **refuse** tant qu'ils sont utilisés : changez-les dans l'interface de `develop`, puis relancez.

- un emplacement de type `$` ;
- un flux en *PROXY protocol* **v2** (2026-11-18-r1 ne connaît que la v1).

### Ce qui ne peut pas être récupéré

La build develop a détruit ces informations. La migration inverse choisit la valeur qui reproduit le
comportement que vous aviez sous develop, donc celui qui fonctionne chez vous depuis la mise à jour :

- **« Spoof host header »** et **« Disable URI sanitisation »**, par hôte et par emplacement : remis à *off*. Si
  vous en aviez besoin avant le 22 octobre, réactivez-les dans l'interface.
- **Surnoms** : recalculés à partir du nom.
- **Éléments supprimés** (hôtes, listes, certificats, utilisateurs) : la build develop les a effacés
  définitivement. Ils étaient déjà invisibles en 2026-11-18-r1.
- **Codes de secours 2FA générés sous develop** (argon2) : 2026-11-18-r1 ne peut pas les vérifier. Ils sont
  retirés, le TOTP reste actif. Régénérez des codes dans l'interface.
- **Option « mTLS bypass auth request »** : elle n'existe pas en 2026-11-18-r1.
- **Buffering « RAM only » et « forced »** (ae6589f) : ils n'existent pas en 2026-11-18-r1. Le buffering reste
  activé, ou désactivé si vous l'aviez désactivé.
- Les **sessions** sont fermées : 2026-11-18-r1 crée de nouvelles clés JWT. Reconnectez-vous et videz le cache
  du navigateur.

## Procédure

1. **Sauvegardez `/data`**, conteneur arrêté :

   ```bash
   docker compose stop npmplus
   tar -C <dossier monté sur /data> -czf npmplus-data-avant-revert.tar.gz .
   ```

2. **Vérifiez la version** actuelle. Elle doit être `2026-10-22-r1-4deba11-2.16.0` ou `ae6589f` :

   ```bash
   docker run --rm --entrypoint jq <image actuelle> -r .version /app/package.json
   ```

3. **Variables d'environnement.** Si vous en avez changé pour la build develop, remettez-les comme pour une
   release, par exemple `GOA_*` ou `NGINX_LOAD_GEOIP2_MODULE`. `COOKIE_SECRET` n'existe que dans `develop`. **Ne
   changez pas `TZ`.** Si vous avez adapté des configurations
   personnalisées (`/data/custom_nginx`, configurations avancées des hôtes) à des directives propres à develop,
   comme le module geoip natif, revenez à la syntaxe 2026-11-18-r1. Faites de même pour un script
   `tls/ech/cron.sh` adapté à develop.

4. **Essai à blanc.** Remplacez l'image par `ghcr.io/nihimia/npmplus-revert:2026-11-18-r1` et ajoutez
   `NPMPLUS_REVERT_DRY_RUN=true` aux variables d'environnement. Au démarrage, l'outil simule tout sur une copie,
   affiche ce qu'il ferait, puis attend sans démarrer NPMplus. Lisez les logs : `docker logs npmplus`.

5. **Migration.** Retirez `NPMPLUS_REVERT_DRY_RUN`, puis recréez le conteneur. Les logs se terminent par
   `done.` et NPMplus 2026-11-18-r1 démarre.

6. **Connectez-vous une fois avec chaque compte** listé dans les logs. Pour un compte dont vous n'avez plus le
   mot de passe : `docker exec npmplus password-reset.js <email> <mot de passe>`. Au redémarrage suivant, les
   logs indiquent : `you can now switch to the official image`.

7. **Image officielle.** Repassez sur `docker.io/zoeyvid/npmplus:2026-11-18-r1`, ou `:latest`. Vérifiez dans
   l'interface que tous les hôtes sont en ligne.

8. **Supprimez** `/data/npmplus-revert-backup-<date>/` quand tout fonctionne. Ce dossier contient des secrets :
   hash de mots de passe et identifiants DNS.

### Annuler la migration inverse

Arrêtez NPMplus. Copiez `database.sqlite` de la sauvegarde vers `npmplus/database.sqlite`, en supprimant
`database.sqlite-wal` et `database.sqlite-shm`. Remettez le contenu de `files/` dans `/data`, puis relancez
l'image develop. Vous pouvez aussi restaurer l'archive faite à l'étape 1.

## Tests

`test/e2e.sh` rejoue tout le scénario avec les vraies images, en `TZ=Europe/Paris`. Il a deux variantes :
`SCENARIO=4deba11`, et `SCENARIO=ae6589f` (par défaut), qui passe ensuite sur `develop` ae6589f.

1. création de données variées en 2026-10-14-r1 : listes d'accès multiples, emplacements HTTP/gRPC/fichiers/PHP,
   certificats personnalisé, mTLS et DNS, 2FA, éléments supprimés ou désactivés, flux, redirections ;
2. passage sur la build develop fautive, puis un mois d'usage : connexions, TOTP activé sous develop, nouvel
   hôte, nouvel utilisateur. Variante `ae6589f` : passage ensuite sur `develop` ae6589f, avec un hôte qui utilise
   ses nouvelles options et un nouvel administrateur ;
3. image de transition, puis image officielle 2026-11-18-r1 ;
4. comparaison avec une **référence** passée directement de 2026-10-14-r1 à 2026-11-18-r1.

Il vérifie notamment :

- l'essai à blanc ne modifie rien ;
- chaque cas de refus ne modifie rien ;
- une installation ancienne, dont les id de migrations ne suivent pas l'ordre d'une installation neuve, est
  acceptée ;
- après la migration inverse, la date de création de chaque ligne et la date d'expiration des certificats sont
  identiques à la référence ;
- le schéma est identique à la référence, texte des `CREATE TABLE` compris ;
- la table `migrations` et les données non touchées par develop sont identiques ;
- les connexions et la 2FA fonctionnent, et un mauvais mot de passe est refusé ;
- `nginx -t` passe ;
- les configurations nginx générées sont identiques à la référence, sauf pour les hôtes modifiés par develop.

```bash
bash test/e2e.sh <dossier de travail vide>
```

`test/gen-reference.mjs` régénère les schémas de référence `revert/reference/*.json`, à partir d'une
installation neuve de 2026-11-18-r1 et d'une base passée par la build develop.

## Construction

Le workflow `.github/workflows/revert-image.yml` construit l'image, lance `test/e2e.sh` et ne publie l'image sur
GHCR que si tous les tests passent. En local :

```bash
docker build -t npmplus-revert:test contrib/revert-dev-2026-10-22
```
