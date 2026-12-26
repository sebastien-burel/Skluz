import Foundation

/// A field of the editor, as its errors name it.
public enum TunnelField: Sendable {
    case name, sshHost, sshPort, user, key, localPort, remoteHost, remotePort, bindAddress, proxyJump, extraArgs

    var label: BilingualText {
        switch self {
        case .name:        BilingualText(french: "Nom", english: "name")
        case .sshHost:     BilingualText(french: "Hôte SSH", english: "SSH host")
        case .sshPort:     BilingualText(french: "Port SSH", english: "SSH port")
        case .user:        BilingualText(french: "Utilisateur", english: "user")
        case .key:         BilingualText(french: "Clé", english: "key")
        case .localPort:   BilingualText(french: "Port local", english: "local port")
        case .remoteHost:  BilingualText(french: "Hôte distant", english: "remote host")
        case .remotePort:  BilingualText(french: "Port distant", english: "remote port")
        case .bindAddress: BilingualText(french: "Adresse d'écoute", english: "listening address")
        case .proxyJump:   "ProxyJump"
        case .extraArgs:   BilingualText(french: "Arguments additionnels", english: "extra arguments")
        }
    }
}

/// Why a `TunnelConfig` cannot be turned into an ssh command.
public enum TunnelValidationError: Error, Equatable, Sendable, BilingualError {
    case controlCharacters(field: TunnelField)
    case invalidHost(field: TunnelField, value: String)
    case invalidUser(String)
    case invalidPort(field: TunnelField, value: Int)
    case invalidProxyJump(String)
    case invalidBindAddress(String)
    case bindRequiresOptIn(String)
    case invalidKeyName(String)
    case managedKeyRequiresSystemMode
    case systemRequiresLocalForward
    case systemRequiresUser
    case systemRequiresManagedKey
    case systemForbidsProxyJump
    case systemForbidsExtraArgs
    case unsafeSystemPath(String)

    public var text: BilingualText {
        switch self {
        case .controlCharacters(let field):
            BilingualText(french: "Le champ « \(field.label.french) » contient des caractères de contrôle.",
                          english: "The “\(field.label.english)” field contains control characters.")
        case .invalidHost(let field, let value):
            BilingualText(french: "\(field.label.french) invalide : « \(value) » (lettres, chiffres, . _ - : ; pas de « - » en tête).",
                          english: "Invalid \(field.label.english): “\(value)” (letters, digits, . _ - : and no leading “-”).")
        case .invalidUser(let value):
            BilingualText(french: "Utilisateur invalide : « \(value) » (lettres, chiffres, . _ - ; pas de « - » en tête).",
                          english: "Invalid user: “\(value)” (letters, digits, . _ - and no leading “-”).")
        case .invalidPort(let field, let value):
            BilingualText(french: "\(field.label.french) invalide : \(value) (1 à 65535).",
                          english: "Invalid \(field.label.english): \(value) (1 to 65535).")
        case .invalidProxyJump(let value):
            BilingualText(french: "ProxyJump invalide : « \(value) ».",
                          english: "Invalid ProxyJump: “\(value)”.")
        case .invalidBindAddress(let value):
            BilingualText(french: "Adresse d'écoute invalide : « \(value) ».",
                          english: "Invalid listening address: “\(value)”.")
        case .bindRequiresOptIn(let value):
            BilingualText(french: "Écouter sur « \(value) » expose le tunnel au réseau : activez explicitement l'option.",
                          english: "Listening on “\(value)” exposes the tunnel to the network: turn the option on explicitly.")
        case .invalidKeyName(let value):
            BilingualText(french: "Nom de clé invalide : « \(value) » (lettres, chiffres, _ et -).",
                          english: "Invalid key name: “\(value)” (letters, digits, _ and -).")
        case .managedKeyRequiresSystemMode:
            BilingualText(french: "Une clé dédiée du service système n'est utilisable qu'en mode Système.",
                          english: "A dedicated key of the system service can only be used in System mode.")
        case .systemRequiresLocalForward:
            BilingualText(french: "Le mode Système ne gère que les redirections locales (-L).",
                          english: "System mode only handles local forwards (-L).")
        case .systemRequiresUser:
            BilingualText(french: "Le mode Système exige un utilisateur SSH explicite.",
                          english: "System mode requires an explicit SSH user.")
        case .systemRequiresManagedKey:
            BilingualText(french: "Le mode Système exige une clé dédiée du service système.",
                          english: "System mode requires a dedicated key of the system service.")
        case .systemForbidsProxyJump:
            BilingualText(french: "ProxyJump n'est pas autorisé en mode Système.",
                          english: "ProxyJump is not allowed in System mode.")
        case .systemForbidsExtraArgs:
            BilingualText(french: "Les arguments additionnels ne sont pas autorisés en mode Système.",
                          english: "Extra arguments are not allowed in System mode.")
        case .unsafeSystemPath(let path):
            BilingualText(french: "Chemin système inutilisable : « \(path) ».",
                          english: "Unusable system path: “\(path)”.")
        }
    }
}
