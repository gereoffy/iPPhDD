import AppKit
import SwiftUI

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showSettings = false
    @State private var showLog = false
    @State private var deletePlan: AppModel.DeletePlan?
    @State private var showDeleteConfirm = false

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            if model.phase == .ready {
                HStack {
                    Picker("Szűrő", selection: $model.filter) {
                        ForEach(AssetFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Picker("Év", selection: $model.yearFilter) {
                        Text("Minden év").tag(Int?.none)
                        Divider()
                        ForEach(model.years, id: \.year) { y in
                            Text("\(String(y.year))  (\(y.count))").tag(Int?.some(y.year))
                        }
                    }
                    .pickerStyle(.menu)
                    .fixedSize()
                    Spacer()
                    Text("Shift+kattintás: tartomány · S: sorozat · ⌘A: mind · jobb gomb: előnézet")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .help("Kattintás: kijelölés be/ki · Shift+kattintás: tartomány kijelölése · S: sorozat – az utoljára kijelölt kép utáni (régebbi) képet mindig kijelöli, majd továbbhalad, amíg két egymást követő kép között legfeljebb 1 perc telik el · ⌘A: minden látható elem · ⌘D: kijelölés törlése · jobb gomb: előnézet, Finder")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
                PhotoGrid()
            } else {
                PhaseView()
            }
            Divider()
            StatusBar()
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Label(model.deviceName.isEmpty ? "Nincs telefon" : model.deviceName, systemImage: "iphone")
                    .labelStyle(.titleAndIcon)
                    .font(.headline)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("Gyors frissítés (új képek, kedvencek, törlések)") { model.quickSync() }
                    Button("Teljes szinkronizálás (minden adat újraolvasása)") { model.fullSync() }
                    Divider()
                    Button("Újrakapcsolódás a telefonhoz") { model.connect() }
                } label: {
                    Label("Frissítés", systemImage: "arrow.clockwise")
                } primaryAction: {
                    if model.phase == .ready { model.quickSync() } else { model.connect() }
                }
                .help("Kattintás: gyors frissítés. Nyíl: teljes szinkronizálás, újrakapcsolódás.")
                .disabled(model.operation != nil || model.syncStatus != nil)
                Button {
                    model.downloadSelected()
                } label: { Label("Letöltés", systemImage: "square.and.arrow.down") }
                    .help("A kijelölt elemek letöltése ide: \(model.settings.destinationPath)")
                    .disabled(model.selection.isEmpty || model.operation != nil)
                Button(role: .destructive) {
                    deletePlan = model.planDelete()
                    showDeleteConfirm = true
                } label: { Label("Törlés a telefonról", systemImage: "trash") }
                    .help("A kijelölt elemek törlése a telefonról")
                    .disabled(model.selection.isEmpty || model.operation != nil)
                Button { showLog = true } label: { Label("Napló", systemImage: "list.bullet.rectangle") }
                Button { showSettings = true } label: { Label("Beállítások", systemImage: "gearshape") }
            }
        }
        .navigationTitle("iPhone Fotók")
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showLog) { LogView() }
        .alert(model.alert?.title ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        } message: { Text(model.alert?.message ?? "") }
        .alert(deleteTitle, isPresented: $showDeleteConfirm, presenting: deletePlan) { plan in
            if !plan.deletable.isEmpty {
                Button("Törlés (\(plan.deletable.count))", role: .destructive) { model.delete(plan.deletable) }
            }
            Button("Mégse", role: .cancel) {}
        } message: { plan in
            Text(deleteMessage(plan))
        }
        .onAppear { if model.phase == .disconnected { model.connect() } }
    }

    private var deleteTitle: String {
        guard let p = deletePlan else { return "" }
        return p.deletable.isEmpty ? "Nincs törölhető elem" : "\(p.deletable.count) elem törlése a telefonról?"
    }

    private func deleteMessage(_ p: AppModel.DeletePlan) -> String {
        var lines: [String] = []
        if !p.deletable.isEmpty {
            lines.append("A kijelölt elemek VÉGLEGESEN törlődnek a telefonról – nem kerülnek a „Nemrég törölt” albumba, és ezt nem lehet visszavonni.")
        }
        if !p.keptFavorites.isEmpty {
            lines.append("\(p.keptFavorites.count) kedvenc kép a telefonon marad (kihagyva a törlésből).")
        }
        if !p.notDownloaded.isEmpty {
            lines.append("\(p.notDownloaded.count) elem kimarad, mert még nincs ellenőrzötten letöltve. (Ez a védelem a Beállításokban kikapcsolható.)")
        }
        if !p.notInCatalog.isEmpty {
            lines.append("\(p.notInCatalog.count) elem kimarad, mert még nem szerepel a telefon PTP-listájában. Várd meg, amíg az alsó sávban a „Törlés elérhető” felirat megjelenik.")
        }
        if !model.ptpCanDelete && !p.deletable.isEmpty {
            lines.append("Figyelem: a telefon nem jelezte, hogy engedi a törlést. Oldd fel a telefont!")
        }
        return lines.joined(separator: "\n\n")
    }
}

// MARK: - Állapot (kapcsolódás, betöltés, hiba)

struct PhaseView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "iphone.gen3")
                .font(.system(size: 64, weight: .thin))
                .foregroundStyle(.secondary)
            switch model.phase {
            case .connecting:
                ProgressView()
                Text("Kapcsolódás a telefonhoz…")
            case .loading(let msg):
                ProgressView()
                Text(msg).monospacedDigit()
                Text("Nagy könyvtárnál ez fél percig is tarthat.").font(.callout).foregroundStyle(.secondary)
            case .failed(let msg):
                Text("Nem sikerült kapcsolódni").font(.title2)
                Text(msg).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                instructions
                Button("Újrapróbálás") { model.connect() }.keyboardShortcut(.defaultAction)
            default:
                instructions
                Button("Kapcsolódás") { model.connect() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var instructions: some View {
        Text("Csatlakoztasd az iPhone-t USB-kábellel, oldd fel a képernyőzárat,\nés ha a telefon kérdezi, nyomj a „Megbízom” gombra.")
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Rács

struct PhotoGrid: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        CollectionGrid(model: model, sections: model.sections, version: model.sectionsVersion,
                       filter: "\(model.filter.rawValue)-\(model.yearFilter ?? 0)", size: CGFloat(model.thumbSize))
            .overlay {
                if model.sections.isEmpty {
                    ContentUnavailableView("Nincs megjeleníthető elem", systemImage: "photo.on.rectangle",
                                           description: Text("Válassz másik szűrőt."))
                }
            }
    }
}

/// Natív AppKit rács (NSCollectionView): újrahasznosított cellák, fix cellaméret, így
/// 90 ezer elemnél is azonnal rajzol, bármekkorát ugrik a görgetés.
struct CollectionGrid: NSViewRepresentable {
    let model: AppModel
    let sections: [MonthSection]
    let version: Int
    let filter: String
    let size: CGFloat

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        let model: AppModel
        var sections: [MonthSection] = []
        var version = -1
        var filter = ""
        var size: CGFloat = 130
        weak var collectionView: NSCollectionView?

        init(model: AppModel) { self.model = model }

        /// Görgetés úgy, hogy a hónap fejléce a lista tetejére kerüljön (finom animációval).
        @MainActor
        func scroll(toSection s: Int) {
            guard let cv = collectionView, let clip = cv.enclosingScrollView?.contentView,
                  let layout = cv.collectionViewLayout as? NSCollectionViewFlowLayout,
                  sections.indices.contains(s), !sections[s].items.isEmpty,
                  let first = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: s)) else { return }
            let y = first.frame.minY - layout.headerReferenceSize.height - layout.sectionInset.top
            let maxY = max(0, cv.frame.height - clip.bounds.height)
            let target = NSPoint(x: 0, y: min(max(0, y), maxY))
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                clip.animator().setBoundsOrigin(target)
            } completionHandler: {
                cv.enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }

        func numberOfSections(in collectionView: NSCollectionView) -> Int { sections.count }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            sections[section].items.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: ThumbItem.identifier, for: indexPath) as! ThumbItem
            let asset = sections[indexPath.section].items[indexPath.item]
            MainActor.assumeIsolated { item.configure(asset: asset, size: size, model: model) }
            return item
        }

        func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                            at indexPath: IndexPath) -> NSView {
            let v = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: HeaderView.identifier, for: indexPath) as! HeaderView
            let section = sections[indexPath.section]
            MainActor.assumeIsolated { v.configure(section: section, model: model) }
            return v
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: size, height: size)
        layout.minimumInteritemSpacing = 3
        layout.minimumLineSpacing = 3
        layout.sectionInset = NSEdgeInsets(top: 2, left: 8, bottom: 10, right: 8)
        layout.headerReferenceSize = NSSize(width: 100, height: 34)
        layout.sectionHeadersPinToVisibleBounds = true

        let cv = NSCollectionView()
        cv.collectionViewLayout = layout
        cv.isSelectable = false
        cv.backgroundColors = [.clear]
        cv.register(ThumbItem.self, forItemWithIdentifier: ThumbItem.identifier)
        cv.register(HeaderView.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                    withIdentifier: HeaderView.identifier)
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = cv
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false

        let c = context.coordinator
        c.collectionView = cv
        model.scrollToSection = { [weak c] idx in MainActor.assumeIsolated { c?.scroll(toSection: idx) } }
        c.sections = sections
        c.version = version
        c.filter = filter
        c.size = size
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        guard let cv = c.collectionView, let layout = cv.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        var reload = false
        if c.size != size {
            c.size = size
            layout.itemSize = NSSize(width: size, height: size)
            reload = true
        }
        if c.version != version {
            c.version = version
            c.sections = sections
            reload = true
        }
        if reload { cv.reloadData() }
        if c.filter != filter {
            c.filter = filter
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if let target = model.pendingScrollSection {
            model.pendingScrollSection = nil
            DispatchQueue.main.async { [weak c] in
                cv.layoutSubtreeIfNeeded()
                c?.scroll(toSection: target)
            }
        }
    }
}

final class ThumbItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("ThumbItem")
    private var host: NSHostingView<AnyView>?

    override func loadView() { view = NSView() }

    @MainActor
    func configure(asset: PhotoAsset, size: CGFloat, model: AppModel) {
        let root = AnyView(ThumbCell(asset: asset, size: size).id(asset.id).environment(model))
        if let host {
            host.rootView = root
        } else {
            let h = NSHostingView(rootView: root)
            h.frame = view.bounds
            h.autoresizingMask = [.width, .height]
            view.addSubview(h)
            host = h
        }
    }
}

final class HeaderView: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("HeaderView")
    private var host: NSHostingView<AnyView>?

    @MainActor
    func configure(section: MonthSection, model: AppModel) {
        let root = AnyView(SectionHeader(section: section).environment(model))
        if let host {
            host.rootView = root
        } else {
            let h = NSHostingView(rootView: root)
            h.frame = bounds
            h.autoresizingMask = [.width, .height]
            addSubview(h)
            host = h
        }
    }
}

struct SectionHeader: View {
    @Environment(AppModel.self) private var model
    let section: MonthSection

    static func capitalized(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    var body: some View {
        let selected = section.items.reduce(0) { model.selection.contains($1.id) ? $0 + 1 : $0 }
        let older = model.step(from: section, older: true)
        let newer = model.step(from: section, older: false)
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                Button { model.jump(from: section, older: true) } label: {
                    Image(systemName: "chevron.left").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(older == nil)
                .help(model.stepHelp(from: section, older: true))
                Text(Self.capitalized(section.title)).font(.headline)
                    .frame(minWidth: 130)
                Button { model.jump(from: section, older: false) } label: {
                    Image(systemName: "chevron.right").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(newer == nil)
                .help(model.stepHelp(from: section, older: false))
            }
            Text("\(section.items.count) elem" + (selected > 0 ? " · \(selected) kijelölve" : ""))
                .foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            Button("Mind kijelölése") { model.select(section: section, true) }
                .buttonStyle(.link)
            if selected > 0 {
                Button("Kijelölés törlése") { model.select(section: section, false) }
                    .buttonStyle(.link)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.bar)
    }
}

struct ThumbCell: View {
    @Environment(AppModel.self) private var model
    let asset: PhotoAsset
    let size: CGFloat
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        let selected = model.selection.contains(asset.id)
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.12))
            if let image {
                if model.thumbFit {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(nsImage: image).resizable().scaledToFill()
                }
            } else if failed {
                Image(systemName: asset.isVideo ? "video" : "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .overlay(alignment: .topTrailing) {
            if asset.isFavorite {
                // fehér körben piros szív, a bélyegkép méretével együtt nő
                let d = min(max(size * 0.15, 20), 34)
                Image(systemName: "heart.fill")
                    .font(.system(size: d * 0.52, weight: .bold))
                    .foregroundStyle(.red)
                    .offset(y: d * 0.03)
                    .frame(width: d, height: d)
                    .background(Circle().fill(.white))
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .padding(5)
                    .help("Kedvenc")
            }
        }
        .overlay(alignment: .bottomLeading) { badges }
        .overlay(alignment: .bottomTrailing) {
            if model.isDownloaded(asset) {
                Image(systemName: "arrow.down.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .green)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .padding(5)
                    .help("Letöltve")
            }
        }
        .overlay {
            if selected {
                // kedvencnél piros keret: jelzi, hogy törléskor a telefonon marad
                let tint: Color = asset.isFavorite ? .red : .accentColor
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(tint.opacity(0.18))
                    Rectangle().strokeBorder(tint, lineWidth: 3)
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, tint)
                        .font(.title3)
                        .padding(4)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            let f = NSEvent.modifierFlags
            model.click(asset, shift: f.contains(.shift), command: f.contains(.command))
        }
        .contextMenu {
            Button("Megnyitás Előnézetben") { model.preview(asset) }
            if model.isDownloaded(asset) {
                Button("Megjelenítés a Finderben") { model.revealInFinder(asset) }
            }
            Divider()
            Text(asset.filename)
            Text(asset.date.formatted(date: .long, time: .shortened))
            if let lat = asset.latitude, let lon = asset.longitude {
                Text(String(format: "GPS: %.5f, %.5f", lat, lon))
            }
            if asset.fileSize > 0 { Text(formatBytes(asset.fileSize)) }
        }
        .help("\(asset.filename) – \(asset.date.formatted(date: .abbreviated, time: .shortened))")
        .task(id: asset.id) {
            if let c = model.thumbnails.cached(asset.id) { image = c; return }
            let img = await model.thumbnails.image(for: asset)
            if Task.isCancelled { return }
            image = img
            failed = img == nil
        }
    }

    @ViewBuilder private var badges: some View {
        HStack(spacing: 4) {
            if asset.isVideo {
                Image(systemName: "video.fill")
                if asset.duration > 0 {
                    Text(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
                }
            }
            if asset.isLive { Image(systemName: "livephoto") }
            if asset.isEdited { Image(systemName: "slider.horizontal.3") }
            if asset.hasLocation { Image(systemName: "location.fill") }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.8), radius: 2)
        .padding(5)
    }
}

// MARK: - Állapotsor

struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 14) {
            if model.phase == .ready {
                Text("\(model.assets.count) elem · \(model.favoriteCount) kedvenc · \(model.downloaded.count) letöltve")
                    .foregroundStyle(.secondary)
                if !model.selection.isEmpty {
                    Text("Kijelölve: \(model.selection.count) (\(formatBytes(model.selectedBytes)))")
                        .fontWeight(.semibold)
                    Button("Kijelölés törlése") { model.clearSelection() }.buttonStyle(.link)
                }
            }
            Spacer()
            if let st = model.syncStatus ?? model.sizeStatus {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(st).foregroundStyle(.secondary)
                }
            }
            if let op = model.operation {
                // Jobbra igazítva: a folyamatjelző mindig ugyanott marad, a változó hosszúságú
                // szövegek balra nőnek.
                VStack(alignment: .trailing, spacing: 2) {
                    Text(op.title + (op.detail.isEmpty ? "" : " – \(op.detail)"))
                        .lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 8) {
                        Text(op.eta).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView(value: op.fraction).frame(width: 220)
                    }
                }
                Button("Megszakítás") { model.cancelOperation() }.disabled(op.cancelled)
            } else {
                ptpStatus
            }
            Picker("Bélyegkép", selection: $model.thumbFit) {
                Image(systemName: "square.fill").help("Négyzetes: kitölti a cellát (a széleket levágja)").tag(false)
                Image(systemName: "rectangle.ratio.4.to.3").help("Teljes kép: kicsinyítve, vágás nélkül").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Bélyegképek: négyzetes (vágott) vagy teljes kép")
            Slider(value: $model.thumbSize, in: 70...300) {
                Image(systemName: "square.grid.3x3")
            }
            .frame(width: 140)
            .help("Bélyegkép méret")
        }
        .font(.callout)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    @ViewBuilder private var ptpStatus: some View {
        switch model.ptpState {
        case .idle:
            EmptyView()
        case .searching:
            Label("Törlés előkészítése: telefon keresése…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .opening:
            Label("Törlés előkészítése: engedélyezd a telefonon a fotók elérését!", systemImage: "iphone.and.arrow.forward")
                .foregroundStyle(.orange)
                .help("Ha a telefon megkérdezi, hogy a számítógép hozzáférhet-e a fotókhoz és videókhoz, válaszd az Engedélyezés lehetőséget.")
        case .loading(let n):
            Label("Törlés előkészítése: a telefon listáz (\(n) / \(model.assets.count))", systemImage: "hourglass")
                .foregroundStyle(.secondary)
                .help("A törléshez a telefonnak az Image Capture-féle (PTP) listát is el kell készítenie. Ez nagy könyvtárnál percekig tarthat; közben lehet böngészni és letölteni.")
        case .ready:
            Label("Törlés elérhető", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .failed(let msg):
            Label("Törlés nem elérhető", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).help(msg)
        case .blocked:
            Label("Törlés nem elérhető: húzd ki és dugd vissza a telefont, majd oldd fel", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .help("A telefon nem nyitott PTP-munkamenetet (pl. mert egy másik program – Image Capture, Fotók – vagy egy beragadt rendszerfolyamat fogja). A program 5 másodpercenként újrapróbálja. Ha nem segít: zárd be az Image Capture-t és a Fotókat; végső esetben Terminálban: killall mscamerad-xpc")
        }
    }
}

// MARK: - Beállítások

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("Letöltés") {
                    LabeledContent("Célmappa") {
                        HStack {
                            Text(model.settings.destinationPath).lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                            Button("Módosítás…") { chooseFolder() }
                        }
                    }
                    Picker("Mappaszerkezet", selection: $model.settings.folderScheme) {
                        ForEach(DownloadSettings.FolderScheme.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Szerkesztett változat letöltése is (IMG_E….JPG)", isOn: $model.settings.includeEdited)
                    Toggle("Live Photo videórészének letöltése (.MOV)", isOn: $model.settings.includeLiveVideo)
                    Toggle("Fájl dátuma = a fotó készítési ideje", isOn: $model.settings.setFileDates)
                }
                Section("Metaadatok") {
                    Toggle("Kedvencek: 5 csillagos értékelés (XMP Rating) a fájlba", isOn: $model.settings.favoriteRating)
                    Toggle("Kedvencek: Finder-címke", isOn: $model.settings.favoriteFinderTag)
                    if model.settings.favoriteFinderTag {
                        TextField("Címke neve", text: $model.settings.favoriteTagName)
                    }
                    Toggle("Hiányzó GPS pótlása a telefon adatbázisából", isOn: $model.settings.fillMissingGPS)
                    Text("Az eredeti EXIF-adatok (GPS, dátum, fényképezőgép) mindig változatlanul megmaradnak, a képet a program nem tömöríti újra. Ha az értékelés nem írható biztonságosan a fájlba, a program .xmp oldalfájlt készít mellé.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Törlés") {
                    Toggle("Kedvencek megtartása a telefonon (törléskor kihagyja őket)", isOn: $model.settings.keepFavoritesOnPhone)
                    Toggle("Csak a már ellenőrzötten letöltött elemek törölhetők", isOn: $model.settings.deleteOnlyDownloaded)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Kész") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 620, height: 600)
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Kiválasztás"
        p.directoryURL = model.settings.destination
        if p.runModal() == .OK, let url = p.url { model.settings.destinationPath = url.path }
    }
}

// MARK: - Napló

struct LogView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List(Array(model.log.enumerated()), id: \.offset) { i, line in
                    Text(line).font(.system(.callout, design: .monospaced)).textSelection(.enabled).id(i)
                }
                .onAppear { proxy.scrollTo(model.log.count - 1, anchor: .bottom) }
            }
            HStack {
                Button("Másolás vágólapra") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.log.joined(separator: "\n"), forType: .string)
                }
                Spacer()
                Button("Bezárás") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 760, height: 480)
    }
}
