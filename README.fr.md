<p align="center">
  <img src="Skluz/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" alt="Icône de Skluz">
</p>

<h1 align="center">Skluz</h1>

<p align="center">
  Vos tunnels SSH dans la barre de menus du Mac.<br>
  <a href="README.md">English</a> · Français
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.fr.png">
    <img src="docs/images/menu-light.fr.png" width="360" alt="Le menu de Skluz : deux tunnels ouverts et un arrêté">
  </picture>
</p>

*Skluz* veut dire « écluse » en breton : on ouvre, on ferme, on règle le
passage.

L'app est en français et en anglais, et suit la langue du Mac.

## Ce que fait Skluz

- **Ouvrir et fermer un tunnel en un clic** : redirection locale (`-L`),
  distante (`-R`) ou proxy SOCKS (`-D`).
- **Utiliser votre configuration SSH** : Skluz lance le `ssh` de macOS, avec
  vos clés, votre agent et les alias de `~/.ssh/config`, qu'il ne modifie
  jamais.
- **Reconnecter** un tunnel coupé, si vous activez l'option, et l'ouvrir au
  lancement de l'app.
- **Garder des tunnels sans session ouverte** : un service système les ouvre
  dès le démarrage du Mac. Utile pour un Mac mini administré à distance.
- **Répondre à un assistant** par le protocole MCP : il peut vérifier un tunnel
  et, si vous le permettez, le relancer.

## Installer

Il faut **macOS 26.5** ou plus récent, sur Apple Silicon ou Intel.

Les versions publiées se trouvent dans les
[Releases](https://github.com/sebastien-burel/Skluz/releases), signées et
notarisées :

- **`Skluz-<version>.pkg`**, recommandé : l'app est installée comme l'exige le
  service système.
- **`Skluz-<version>.dmg`** : à glisser dans Applications. Cela suffit pour les
  tunnels de session.

Skluz s'affiche dans la barre de menus, sans icône dans le Dock.

## Premier tunnel

1. Cliquer sur l'icône de Skluz, puis sur « Nouveau tunnel ».
2. Donner un nom, choisir le type, indiquer le serveur et les ports. Un alias
   de `~/.ssh/config` suffit comme serveur.
3. « Tester », puis « Enregistrer ».

Skluz ne demande ni ne garde de mot de passe : la connexion doit fonctionner
avec une clé SSH.

## Deux modes

| | Session | Système |
|---|---|---|
| Ouvert par | l'app | un service lancé avec le Mac |
| Sans session ouverte | non | oui |
| Types | `-L`, `-R`, `-D` | `-L` |
| Clés | les vôtres et l'agent SSH | une clé dédiée, à restreindre côté serveur |
| Après une coupure | cinq essais, si l'option est activée | réessaie sans fin |

Le service système s'active dans les Préférences et demande un compte
administrateur. Sa commande `skluz` donne l'état de ses tunnels, y compris en
SSH :

```sh
skluz status    # tableau des tunnels Système
skluz check     # code de sortie 0 si tous les tunnels activés sont ouverts
```

Guide complet : [docs/SKLUZD.fr.md](docs/SKLUZD.fr.md).

## Piloter depuis un assistant

L'app contient un serveur MCP, **éteint par défaut** et accessible seulement
depuis ce Mac. Une fois activé, il laisse un assistant lister les tunnels,
vérifier qu'ils transportent des données et lire leur journal. Démarrer, arrêter
et relancer demandent une autorisation de plus. Un assistant ne peut jamais
créer un tunnel, en modifier un ni toucher aux clés.

Activation, commandes et diagnostic : [docs/MCP.fr.md](docs/MCP.fr.md).

## Sécurité

- Skluz ne passe jamais par un shell : les arguments vont directement à
  `/usr/bin/ssh`.
- Une clé d'hôte qui a changé bloque la connexion.
- Le service système tourne en root. Il n'accepte que des options ssh
  prédéfinies et des clés d'hôte que vous avez approuvées.
- Ses clés dédiées n'ont pas de passphrase, puisqu'elles servent avant toute
  ouverture de session. Skluz fournit la ligne `authorized_keys` qui limite
  chacune à ses tunnels.

## Compiler

Avec Xcode 27, sans dépendance externe :

```sh
git clone https://github.com/sebastien-burel/Skluz.git
cd Skluz
xcodebuild -project Skluz.xcodeproj -scheme Skluz -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
open build/DerivedData/Build/Products/Release/Skluz.app
```

Cette version gère les tunnels de session. Le mode Système exige une app signée
par Haruni : le service refuse toute autre signature.

Tests :

```sh
swift test --package-path SkluzCore
```

## Désinstaller

- **Avec le service système** : Préférences → Désinstallation →
  « Désinstaller Skluz… », ou le paquet `Skluz-Uninstall-<version>.pkg`.
- **Sans lui** : quitter Skluz et mettre l'app à la corbeille.

Les tunnels de session restent dans `~/Library/Application Support/Skluz`.

## Documentation

- [Service système et commande `skluz`](docs/SKLUZD.fr.md)
- [Assistants (MCP)](docs/MCP.fr.md)
- Choix de conception : [app](PLAN_SKLUZ.md), [service système](docs/PLAN_SKLUZD.md),
  [serveur MCP](docs/PLAN_MCP.md)

## Licence

Code sous [licence MIT](LICENSE). © 2026 Haruni SAS.
