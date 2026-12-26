# Piloter les tunnels depuis un assistant (MCP)

[English](MCP.md) · Français

Skluz peut répondre à un assistant installé sur ce Mac, comme TyKaoz, par le
protocole MCP. Le modèle peut alors lister, vérifier et, si vous le permettez,
démarrer, arrêter et relancer vos tunnels **existants**. Il ne peut ni en
créer, ni en modifier, ni toucher aux clés.

Le serveur vit dans l'app de barre de menus : **Skluz doit être lancé**. Il est
éteint tant que vous ne l'activez pas, et une mise à jour ne l'active jamais.
Les choix de conception sont dans [`PLAN_MCP.md`](PLAN_MCP.md).

Les commandes et les réponses données à l'assistant sont en anglais, quelle que
soit la langue de l'app.

## Activer

1. Préférences → **Assistants (MCP)** → « Laisser un assistant consulter les
   tunnels ».
2. Copier le **jeton** tout de suite : il n'est affiché qu'une fois.
3. Choisir l'accès :
   - **Lecture seule** (par défaut) : lister, vérifier, lire le journal ;
   - **Lecture et pilotage** : aussi démarrer, arrêter et relancer.

Un changement d'accès vaut dès la requête suivante.

## Connecter TyKaoz

Dans TyKaoz, Réglages → **Connecteurs** → « Ajouter un connecteur » :

| Champ | Valeur |
|---|---|
| Nom | `Skluz` |
| Adresse | `http://127.0.0.1:8820/mcp` |
| Jeton d'accès | le jeton copié |

Écrire `127.0.0.1`, pas `localhost` : avec `localhost`, un autre programme
pourrait recevoir le jeton.

- Changer l'accès dans Skluz change la liste des commandes. Quand TyKaoz la
  relit (à son lancement ou avec « Actualiser la liste des outils »), il
  suspend le connecteur jusqu'à « Accepter les changements ».
- Le pilotage demande votre accord à chaque appel, sauf si vous choisissez
  « Toujours pour cet outil ».
- Chaque commande a son propre interrupteur dans les réglages du connecteur.

## Les commandes

| Commande | Effet |
|---|---|
| `list_tunnels` | Nom, mode, état, port, destination, durée, dernière erreur |
| `check_tunnel` | Ouvre une connexion dans le tunnel et dit s'il transporte des données |
| `tunnel_logs` | Dernières lignes écrites par ssh (200 au plus) |
| `start_tunnel` | Démarre un tunnel arrêté |
| `stop_tunnel` | Arrête un tunnel |
| `restart_tunnel` | Relance un tunnel en marche, en échec ou en reconnexion ; refuse un tunnel arrêté |

Pour un tunnel **Système**, démarrer et arrêter sont durables : l'état demandé
survit au redémarrage du Mac. Le pilotage de ces tunnels, comme la lecture de
leur journal, demande un compte administrateur.

## Ce que voit le modèle

Noms, états, ports, serveurs et destinations des tunnels. Jamais la clé,
l'utilisateur ni les options ssh, **sauf si ssh les écrit lui-même** dans une
erreur ou dans son journal. Avec un modèle en ligne, ces réponses partent chez
son fournisseur.

Une partie du journal vient du serveur distant. Skluz la cite après « > », la
nettoie et la limite, mais elle reste du texte écrit par un tiers.

## Révoquer ou remplacer le jeton

Préférences → Assistants (MCP) → **Régénérer…** : l'ancien jeton est refusé
aussitôt. Dans TyKaoz, retirer le connecteur puis l'ajouter de nouveau avec le
nouveau jeton ; les accords « Toujours » sont à redonner.

Pour tout couper, désactiver « Laisser un assistant consulter les tunnels ».

Skluz ne garde que l'empreinte du jeton, dans
`~/Library/Application Support/Skluz/mcp.json`. Un jeton perdu ne se retrouve
pas : il faut en générer un autre.

**Port déjà pris.** Si le menu affiche « Le port 8820 est déjà pris par un
autre programme », ce programme a pu recevoir le jeton. Le trouver avec
`lsof`, l'arrêter, puis **régénérer le jeton**. Se contenter de « Réessayer »
garderait l'ancien.

**Changer de port.** Quitter Skluz, modifier `port` dans `mcp.json` (rester
sous 49152), relancer Skluz, puis ajouter de nouveau le connecteur dans TyKaoz.

## Depuis un autre Mac

Skluz n'écoute que sur ce Mac, et aucun réglage ne change cela. Pour y accéder
d'ailleurs, passer par un tunnel SSH ouvert **depuis l'autre Mac** :

```sh
ssh -N -L 127.0.0.1:8821:127.0.0.1:8820 utilisateur@mac-de-skluz
```

L'adresse à donner à TyKaoz, sur l'autre Mac, est alors
`http://127.0.0.1:8821/mcp`. Le port 8821 évite le conflit si Skluz y tourne
aussi. Skluz doit être lancé sur le premier Mac, donc avec une session ouverte.

## Diagnostic

```sh
# Qui écoute sur le port ? Skluz attendu, sur 127.0.0.1 seulement
lsof -nP -iTCP:8820 -sTCP:LISTEN

# Sans jeton : 401 attendu
curl -s -o /dev/null -w '%{http_code}\n' --noproxy '*' http://127.0.0.1:8820/mcp

# Appels reçus : commande, tunnel, résultat (ni jeton, ni réponses)
/usr/bin/log show --last 1h --info \
  --predicate 'subsystem == "net.haruni.skluz" AND category == "mcp"'
```

Un appel complet, sans laisser le jeton dans l'historique du shell ni dans la
liste des processus :

```sh
read -rs JETON      # coller le jeton, puis Entrée
printf 'Authorization: Bearer %s' "$JETON" |
curl -s --noproxy '*' http://127.0.0.1:8820/mcp -H @- \
  -H 'Content-Type: application/json' -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/call' -H 'Mcp-Name: list_tunnels' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_tunnels","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
unset JETON
```

| Symptôme | Cause et remède |
|---|---|
| Connexion refusée | Skluz n'est pas lancé, ou l'accès est désactivé. |
| 401 | Jeton absent, faux ou remplacé depuis. |
| 403 | Requête d'une page web, ou adresse autre que `127.0.0.1` ou `localhost`. |
| 400 | Client d'une révision MCP plus ancienne : Skluz parle la 2026-07-28. |
| « is not allowed: Skluz only grants reading » | Choisir « Lecture et pilotage » dans les Préférences. |
| « One control command at a time » | Attendre la réponse de la précédente. Si cela dure plus d'une minute, relancer Skluz. |
| « The system service does not run the version of the app yet » | Mise à jour en cours : réessayer. Sinon, voir [`SKLUZD.fr.md`](SKLUZD.fr.md). |
| « mcp.json est illisible » | L'accès reste fermé ; l'activer de nouveau crée un nouveau jeton. |
| TyKaoz suspend le connecteur | La liste des commandes a changé, souvent après un changement d'accès : relire, puis accepter. |
