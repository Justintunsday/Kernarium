// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AppIntents
import CoreSpotlight
import Foundation

#if compiler(>=6.4)
/// Add to Home Screen is an App Intent: one entity for each Android app that
/// has a launcher icon, and one intent that brings Andarium to the front and
/// opens it. Apple's Shortcuts shows the entities as tiles under Andarium, and
/// a held tile adds an icon to the Home Screen with the entity's picture and
/// name. Search and Siri find the same entities. There is no URL scheme, no
/// extension and no shared container: the intent runs in Andarium's process.
///
/// The entity, its query, the intent and the shortcut are all from iOS 27: the
/// system lists an action for an entity and its query (Find) by what the
/// build's metadata says of them, so an entity that exists before iOS 27 would
/// leave Shortcuts a Find action for apps that no query gives
/// (`IPadAppHost.offersAddToHomeScreen`).
///
/// An entity's identity is `package/class` of the app's launcher activity,
/// which is the same on every launch and after a reinstall and needs no table
/// to be read back: a Home Screen icon made before Android was erased finds its
/// app again when the app is installed again. An app of a virtual machine the
/// person made has that virtual machine's identifier in front
/// (`AndroidAppIdentity`), so its icon never opens the app of the same name in
/// another; every identity without one is the ordinary virtual machine's, as
/// every earlier version made it.
@available(iOS 27.0, *)
nonisolated struct AndroidAppEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Android App"
    static let defaultQuery = AndroidAppQuery()

    let id: String
    /// The app's name in the language Android is in.
    let name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// An app of the virtual machine this process runs.
    init(_ app: AndroidApp) {
        let identity = AndroidAppIdentity(owner: AndroidAppsHub.shared.owner, component: app.component)
        self.init(id: identity.identifier, name: app.label)
    }

    /// The app's identifier in the cache, without the virtual machine's.
    var cacheID: String {
        AndroidAppIdentity(identifier: id)?.component.identifier ?? id
    }

    /// The app's artwork, from the cache of the virtual machine this process
    /// runs and only for its own apps: the app of another virtual machine, or of
    /// one that no longer exists, may look different and is shown with the
    /// fallback picture (the cache here is not its).
    var iconData: Data? {
        guard let identity = AndroidAppIdentity(identifier: id), identity.owner == AndroidAppsHub.shared.owner
        else { return nil }
        return AndroidAppsHub.shared.store.icon(forID: identity.component.identifier)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)", subtitle: "Android",
            image: iconData.map { DisplayRepresentation.Image(data: $0) }
                ?? DisplayRepresentation.Image(systemName: "app.dashed"))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = name
        attributes.keywords = ["Android", cacheID.split(separator: "/").first.map(String.init) ?? cacheID]
        attributes.thumbnailData = iconData
        return attributes
    }
}

/// The entities of the cache. An identifier the cache no longer lists but a
/// record remembers (an app removed from Android, or Android erased) is still
/// an entity, so that a Home Screen icon made for it can say the app is gone,
/// and works again after a reinstall. So is an app of another virtual machine,
/// whose icon says which one to choose. The lists, and Spotlight, hold the apps
/// of the virtual machine in use only.
@available(iOS 27.0, *)
nonisolated struct AndroidAppQuery: EnumerableEntityQuery {
    func allEntities() async throws -> [AndroidAppEntity] {
        AndroidAppsHub.shared.entities()
    }

    func entities(for identifiers: [AndroidAppEntity.ID]) async throws -> [AndroidAppEntity] {
        let hub = AndroidAppsHub.shared
        guard hub.publishes else { return [] }
        let store = hub.store
        let catalog = store.catalog()
        let owner = hub.owner
        return identifiers.compactMap { id in
            guard let identity = AndroidAppIdentity(identifier: id) else { return nil }
            let cacheID = identity.component.identifier
            guard identity.owner == owner else {
                // Another virtual machine's cache is not read: the intent says whose app it is.
                return AndroidAppEntity(id: id, name: identity.component.packageName)
            }
            if let app = catalog?.app(withID: cacheID) { return AndroidAppEntity(app) }
            let known = store.record(forID: cacheID)?.label ?? identity.component.packageName
            return AndroidAppEntity(id: id, name: known)
        }
    }

    func suggestedEntities() async throws -> [AndroidAppEntity] {
        AndroidAppsHub.shared.entities()
    }
}

/// The system's own request to index the apps again.
@available(iOS 27.0, *)
extension AndroidAppQuery: IndexedEntityQuery {
    /// The system asks for apps to be indexed again: through the one ordered
    /// path to the index, which judges the switch and the catalog as they are
    /// then and offers only the apps that are listed. A write the index did not
    /// take is thrown, so that the system asks again.
    func reindexEntities(for identifiers: [AndroidAppEntity.ID], indexDescription: CSSearchableIndexDescription) async throws {
        try await AndroidAppsHub.shared.writer.reindex(identifiers)
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await AndroidAppsHub.shared.writer.reindex(nil)
    }
}

/// The error a request that names nothing Android could open ends with, and
/// the one an icon of another virtual machine's app ends with: it names that
/// virtual machine, which the person chooses for the next start.
nonisolated struct AndroidAppRequestError: Error, CustomLocalizedStringResourceConvertible {
    enum Reason: Equatable, Sendable {
        case notAnApp
        case inMachine(String)
        case machineRemoved
    }

    var reason = Reason.notAnApp

    var localizedStringResource: LocalizedStringResource {
        switch reason {
        case .notAnApp: "This isn\u{2019}t an Android app that Andarium can open."
        case let .inMachine(name): "This app is in the profile \u{201C}\(name)\u{201D}."
        case .machineRemoved: "This app\u{2019}s profile no longer exists."
        }
    }
}

/// Opens an app in Android. Andarium comes to the front and starts Android first
/// when it is not running; what happens then is the application's
/// (`AppModel.requestAndroidApp`): the intent only hands the request over.
///
/// From iOS 27, where Shortcuts has a tile for each app; before it the apps are
/// no entities, so Shortcuts offers no action to choose one for. The
/// declaration says so, and a Mac and a Vision Pro of iOS 27 keep the action,
/// which runs by name.
@available(iOS 27.0, *)
struct OpenAndroidAppIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Android App"
    static let description = IntentDescription("Opens an app in Android.")
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "App")
    var target: AndroidAppEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$target)")
    }

    init() {}

    init(target: AndroidAppEntity) {
        self.target = target
    }

    func perform() async throws -> some IntentResult {
        let name = target.name
        // An icon opens only the app of the virtual machine it was made in;
        // before anything starts or is handed over, it is judged against the
        // one this process runs.
        let id: String
        switch AndroidAppsHub.shared.ownership(of: target.id) {
        case let .ours(cacheID): id = cacheID
        case let .another(machine, profile):
            // Home says which profile has the app, and offers to choose it.
            await MainActor.run {
                AndroidAppsHub.shared.model.machines?.elsewhere = VirtualMachineSwitcher.Elsewhere(
                    app: name, id: machine, profile: profile)
            }
            throw AndroidAppRequestError(reason: .inMachine(profile))
        case .removed: throw AndroidAppRequestError(reason: .machineRemoved)
        case .unknown: throw AndroidAppRequestError()
        }
        let accepted = await MainActor.run {
            AndroidAppsHub.shared.model.requestAndroidApp(identifier: id, label: name)
        }
        guard accepted else { throw AndroidAppRequestError() }
        return .result()
    }
}

/// The tiles under Andarium in Shortcuts, and what Siri understands: from iOS
/// 27, as the intent is.
@available(iOS 27.0, *)
nonisolated struct AndroidAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenAndroidAppIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Open an Android app in \(.applicationName)",
            ],
            shortTitle: "Open Android App",
            systemImageName: "square.grid.2x2"
        )
    }
}
#endif
