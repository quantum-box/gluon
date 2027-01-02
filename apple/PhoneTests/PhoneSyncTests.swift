import GluonCore
import XCTest

/// This phone, and another device of the owner that does what a Mac does.
@MainActor final class PhoneSyncTests: PhoneCase {
    private let server = FakeServer()
    private let post = FakePost()

    /// The Mac's vault with its agent's side of sync, but without questions to its owner.
    private struct Mac {
        let vault: PhoneVault, session: UInt64
        let syncer: Syncer
        let me = UUID()
        @MainActor var ask: Syncer.Ask { { [vault, session] op, values in try await vault.pass(session, op, values) } }
        @MainActor func exchange() async {
            syncer.hurry()
            await syncer.flush(session, now: .now, ask)
        }
    }
    private func mac() async throws -> Mac {
        let vault = PhoneVault(Home(folder: place(), group: ""))
        _ = try await vault.look()
        _ = try await vault.bring(try backup(), .password(Self.onMac), newPassword: Self.onMac)
        _ = try await vault.unlock(password: Self.onMac)
        let m = Mac(vault: vault, session: await vault.current, syncer: Syncer(server, post, every: .milliseconds(5)))
        m.syncer.begin(m.session)
        _ = try await m.ask(.syncFound, [])
        await m.exchange()
        return m
    }
    /// The part that answers the Mac's questions.
    private final class Answers: Answering {
        var did: [String] = []
        func offer(_ code: String) async { did.append("offer " + code) }
        func takeUp() async { did.append("take up") }
        func withdraw() { if did.last?.hasPrefix("offer") == true { did.append("withdraw") } }
    }

    /// Some time passes on both.
    private func eventually(_ what: String, _ macs: Mac..., sync: PhoneSync, _ yes: () -> Bool) async throws {
        for _ in 0..<200 {
            if yes() { return }
            for m in macs { await m.exchange() }
            sync.hurry()
            sync.tend()
            await sync.refresh()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("still not: \(what)")
        throw CancellationError()
    }

    func testTheMacsItemsComeByThemselves() async throws {
        let mac = try await mac()
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let answers = Answers()
        sync.answering = answers
        let phone = VaultModel(home, sync: sync)
        await phone.appear()
        sync.hold("something else")
        XCTAssertNotNil(sync.problem)
        XCTAssertNil(sync.held)

        // The code comes first, and waits for the password.
        let told = try await mac.ask(.passwordHint, []).withUnsafeBytes { try Value(reading: $0) }
        var list = try Parts(told, 1)
        var hint = try Parts(try list.next(), 1)
        let code = SyncCode.all(try await mac.syncer.invite(.device, mac.me, mac.ask), phone: "gluon-phone:1:x", hint: try hint.bytes())
        // A good password, but not the Mac's. One in 1024 passes by chance, so look for one that does not.
        var other = Self.onPhone
        while try await mac.vault.fits(other, XCTUnwrap(SyncCode.hint(code))) { other += "!" }
        async let there = mac.syncer.applicant(.device, mac.me, mac.ask)
        sync.hold(code)
        XCTAssertNil(sync.problem)
        await phone.startEmpty(password: other)
        XCTAssertEqual(phone.step, .empty)
        XCTAssertEqual(sync.held, code, "nobody has to scan again for that")
        XCTAssertEqual(phone.problem, said(OtherPassword()))
        await phone.startEmpty(password: Self.onMac)
        XCTAssertEqual(phone.step, .open)
        XCTAssertTrue(phone.items.isEmpty)
        try await wait("the digits") { sync.digits != nil }
        XCTAssertNil(sync.held)
        let digits = try await there
        XCTAssertEqual(sync.digits, digits)
        XCTAssertNil(sync.problem)
        XCTAssertEqual(answers.did, ["offer " + code], "the Mac knows of it before the digits are there")
        await sync.confirm()
        XCTAssertEqual(answers.did, ["offer " + code, "take up"])
        XCTAssertNil(sync.digits)
        XCTAssertEqual(sync.state?.situation, .waiting)
        XCTAssertTrue(phone.items.isEmpty, "the Mac has not said yes")
        await mac.exchange()
        _ = try await mac.ask(.syncAdmit, [.number(3)])
        mac.syncer.part(mac.me)

        try await eventually("the items", mac, sync: sync) { phone.items.count == 4 }
        XCTAssertEqual(phone.items.map(\.name), ["Deploy Token", "Example Bank", "GitHub", "Wi-Fi"])
        XCTAssertEqual(sync.state?.situation, .on)
        let secret = await phone.reveal(phone.items[2], .secret)
        XCTAssertEqual(secret, "dummy-GitHub-1")

        var new = Patch()
        (new.title, new.secret) = ("Added on the Mac", "dummy-new")
        let handle = await mac.vault.handle
        _ = try VaultClient(Direct(handle: XCTUnwrap(handle))).add(.init(number: mac.session), request: UUID(), .token, new)
        try await eventually("the new item", mac, sync: sync) { phone.items.count == 5 }

        // Only the password is another one. The page has to notice, or it would go on showing the old one.
        let before = try XCTUnwrap(phone.items.first { $0.name == "Added on the Mac" })
        let theirs = try await mac.vault.items().first { $0.name == "Added on the Mac" }
        var changed = Patch()
        changed.secret = "dummy-other"
        try VaultClient(Direct(handle: XCTUnwrap(handle))).edit(.init(number: mac.session), XCTUnwrap(theirs), changed)
        try await eventually("the new password", mac, sync: sync) { phone.items.first { $0.id == before.id }.map { $0.revision != before.revision } == true }

        // It goes on after the app was away, and nothing is asked again.
        phone.lock()
        XCTAssertNil(sync.state)
        await phone.closing?.value
        await phone.appear()
        XCTAssertEqual(phone.step, .open)
        try await wait("the state") { sync.state?.situation == .on }

        await sync.leave()
        XCTAssertEqual(sync.state?.situation, .off)
        XCTAssertEqual(phone.items.count, 5)
        phone.lock()
        await phone.closing?.value
        await mac.vault.close()
    }

    /// The Mac is lost. There are only the paper and the password.
    func testThePhoneStartsWithTheSecretKeyAlone() async throws {
        let mac = try await mac()
        let code = try Message(try await mac.ask(.spareNew, [])).text(0)
        _ = try await mac.ask(.spareMake, [.text(code), .text(Self.onMac)])
        for _ in 0..<3 { await mac.exchange() }
        let state = try await mac.syncer.state(mac.ask)
        XCTAssertEqual(state.key, .ready)
        await mac.vault.close()

        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let phone = VaultModel(home, sync: sync)
        await phone.appear()
        await phone.startByKey(code, password: Self.onPhone)
        try await wait("no") { sync.problem != nil }
        XCTAssertEqual(sync.problem, said(Failure.badSecretKey))
        XCTAssertEqual(sync.key, code, "nobody has to scan again for that")
        XCTAssertEqual(sync.state?.situation, .off)
        await phone.startByKey(code.lowercased(), password: Self.onMac)
        try await eventually("the items", sync: sync) { phone.items.count == 4 }
        XCTAssertNil(sync.key)
        XCTAssertNil(sync.problem)
        XCTAssertEqual(sync.state?.devices.filter(\.byKey).map(\.isThis), [true])
        let handle = phone.items.map(\.name)
        await phone.startByKey(code, password: Self.onPhone)
        XCTAssertEqual(phone.items.map(\.name), handle, "what is here is never given up for it")
        phone.lock()
        await phone.closing?.value
    }

    func testACodeCanBeGivenUp() async throws {
        let mac = try await mac()
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let phone = VaultModel(home, sync: sync)
        await phone.appear()
        await phone.startEmpty(password: Self.onPhone)
        let answers = Answers()
        sync.answering = answers
        try await wait("the state") { sync.state?.situation == .off }
        await sync.join("something else")
        answers.did = []
        XCTAssertNotNil(sync.problem)
        XCTAssertNil(sync.digits)
        let code = try await mac.syncer.invite(.device, mac.me, mac.ask)
        let reading = Task { await sync.join(code) } // the Mac does not look
        try await wait("it reads") { sync.working }
        sync.cancel()
        await reading.value
        XCTAssertFalse(sync.working)
        XCTAssertNil(sync.problem)
        XCTAssertNil(sync.digits)
        XCTAssertEqual(answers.did, ["offer " + code, "withdraw"])
        await sync.confirm()
        XCTAssertNotEqual(sync.state?.situation, .waiting)
        phone.lock()
        await phone.closing?.value
        await mac.vault.close()
    }

    /// A phone that is one of the owner's devices.
    private func phone(of mac: Mac, _ sync: PhoneSync) async throws -> VaultModel {
        let phone = VaultModel(home, sync: sync)
        await phone.appear()
        await phone.startEmpty(password: Self.onPhone)
        try await wait("the state") { sync.state?.situation == .off }
        let code = try await mac.syncer.invite(.device, mac.me, mac.ask)
        async let there = mac.syncer.applicant(.device, mac.me, mac.ask)
        await sync.join(code)
        let digits = try await there
        XCTAssertEqual(sync.digits, digits)
        await sync.confirm()
        await mac.exchange()
        _ = try await mac.ask(.syncAdmit, [.number(3)])
        mac.syncer.part(mac.me)
        try await eventually("the items", mac, sync: sync) { phone.items.count == 4 && sync.sharing != nil }
        return phone
    }

    func testChangesOnThePhoneReachTheMac() async throws {
        let mac = try await mac()
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let phone = try await phone(of: mac, sync)
        XCTAssertTrue(phone.canEdit)
        func macs(_ name: String) async throws -> Item? { try await mac.vault.items().first { $0.name == name } }
        func reaches(_ what: String, _ yes: (Mac) async throws -> Bool) async throws {
            for _ in 0..<200 {
                if try await yes(mac) { return }
                sync.tend()
                await mac.exchange()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail("still not: \(what)")
            throw CancellationError()
        }

        phone.add()
        let new = try XCTUnwrap(phone.editing)
        new.draft.addresses[0].site.url = "shop.example.com"
        new.nameAfterSite()
        XCTAssertEqual(new.draft.title, "shop.example.com")
        (new.draft.username, new.draft.secret) = ("hanako", "dummy-shop")
        await phone.save()
        XCTAssertNil(new.problem)
        XCTAssertNil(phone.editing)
        XCTAssertEqual(phone.items.count, 5)
        try await reaches("the new item") { _ in try await macs("shop.example.com") != nil }
        let there = try await macs("shop.example.com")
        XCTAssertEqual(there?.sites, [Site(url: "https://shop.example.com")])
        let secret = try await mac.vault.reveal(XCTUnwrap(there).id, .secret)
        XCTAssertEqual(secret, "dummy-shop")

        // Only what was touched is another one.
        let github = try XCTUnwrap(phone.items.first { $0.name == "GitHub" })
        phone.edit(github)
        try XCTUnwrap(phone.editing).draft.title = "GitHub at work"
        // The owner looks something up in another app.
        phone.lock()
        await phone.closing?.value
        XCTAssertFalse(phone.canEdit)
        await phone.appear()
        try await wait("the state") { phone.canEdit }
        XCTAssertEqual(phone.editing?.draft.title, "GitHub at work")
        await phone.save()
        XCTAssertNil(phone.editing)
        try await reaches("the new name") { _ in try await macs("GitHub at work") != nil }
        let renamed = try await macs("GitHub at work")
        let kept = try await mac.vault.reveal(XCTUnwrap(renamed).id, .secret)
        XCTAssertEqual(kept, "dummy-GitHub-1")

        // The editor was opened on what is no longer there.
        phone.edit(github)
        let late = try XCTUnwrap(phone.editing)
        late.draft.title = "Too late"
        await phone.save()
        XCTAssertTrue(late.conflict)
        XCTAssertTrue(phone.editing === late, "nothing typed is lost")
        XCTAssertNil(phone.items.first { $0.name == "Too late" })
        phone.dropEditing()

        // How it is kept goes both ways, and the password from before stays to be read.
        let bank = try XCTUnwrap(phone.items.first { $0.name == "Example Bank" })
        await phone.arrange(bank) { ($0.favorite, $0.tags) = (true, ["Money"]) }
        try await reaches("the tag") { _ in try await macs("Example Bank")?.shelf.tags == ["Money"] }
        let onMac = try await macs("Example Bank")
        XCTAssertEqual(onMac?.shelf.favorite, true)
        phone.filter = .tag("Money")
        phone.edit(try XCTUnwrap(phone.items.first { $0.name == "Example Bank" }))
        try XCTUnwrap(phone.editing).draft.secret = "dummy-Bank-new"
        await phone.save()
        let after = try XCTUnwrap(phone.items.first { $0.name == "Example Bank" })
        XCTAssertEqual(after.shelf.earlier.count, 1)
        XCTAssertEqual(after.shelf.tags, ["Money"])
        let before = await phone.reveal(after, .earlier(0))
        XCTAssertEqual(before, "dummy-Bank-2")
        await phone.arrange(after) { $0.archived = true }
        XCTAssertEqual(phone.filter, .all, "nothing in use has the tag")
        XCTAssertFalse(phone.items.filter(phone.isListed).contains { $0.name == "Example Bank" })
        try await reaches("the archive") { _ in try await macs("Example Bank")?.shelf.archived == true }

        var name = SpaceName(nil, among: phone.spaces)
        name.new = "Work"
        await phone.name(name)
        let work = try XCTUnwrap(phone.spaces.last)
        XCTAssertEqual(work.name, "Work")
        XCTAssertEqual(phone.filter, .space(work), "the new one is in view")
        await phone.arrange(try XCTUnwrap(phone.items.first { $0.name == "GitHub at work" })) { $0.space = work.id }
        try await reaches("the vault") { _ in
            let there = try await mac.vault.spaces()
            return try await macs("GitHub at work")?.shelf.space == work.id && there.contains(work)
        }
        await phone.drop(work, trash: false)
        XCTAssertEqual(phone.filter, .all)
        XCTAssertEqual(phone.spaces.count, 1)
        try await reaches("the end of the vault") { _ in try await mac.vault.spaces().count == 1 }

        await phone.delete(try XCTUnwrap(phone.items.first { $0.name == "Wi-Fi" }))
        XCTAssertEqual(phone.items.count, 4)
        try await reaches("the deletion") { _ in try await macs("Wi-Fi") == nil }

        await phone.duplicate(try XCTUnwrap(phone.items.first { $0.name == "Example Bank" }))
        try await reaches("the copy") { _ in try await macs("Example Bankのコピー") != nil }
        await phone.keepMade("made on the phone", site: "example.com")
        let made = await phone.made()
        XCTAssertEqual(made?.map(\.site), ["example.com"])

        // Without sync the next backup would undo it.
        await sync.leave()
        XCTAssertFalse(phone.canEdit)
        phone.add()
        XCTAssertNil(phone.editing)
        await phone.lockHere()
        await phone.closing?.value
        await mac.vault.close()
    }

    /// Without opening the app: only the sheet over another one.
    func testWhatIsSavedInAnotherAppReachesTheMac() async throws {
        let mac = try await mac()
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let phone = try await phone(of: mac, sync)
        phone.lock()
        await phone.closing?.value
        func macs(_ name: String) async throws -> [Item] {
            await mac.exchange()
            return try await mac.vault.items().filter { $0.name == name }
        }
        var filled: FillModel.Filled?
        func save(_ request: FillModel.Ask) async throws -> FillModel {
            let model = FillModel(home, Syncer(server, post, every: .milliseconds(5)))
            filled = nil
            model.start(request) { filled = $0 }
            guard case .offer = model.step else { XCTFail("\(model.step)"); return model }
            model.look()
            try await wait("an answer") { model.step != .looking && model.step != .sending || filled != nil }
            return model
        }
        func typed(_ page: String, _ user: String, _ password: String) -> FillModel.Typed {
            .init(page: .address(page), name: URL(string: page)?.host() ?? "", user: user, password: password, visit: "1")
        }
        func isSaved() -> Bool { if case .saved = filled { true } else { false } }

        let new = typed("https://shop.example.com/join?a=b", "hanako", "dummy-shop")
        _ = try await save(.save(new))
        XCTAssertTrue(isSaved())
        XCTAssertTrue(FillModel.isSaved(new))
        XCTAssertFalse(FillModel.isSaved(typed("https://shop.example.com", "hanako", "dummy-shop-2")))
        let shops = try await macs("shop.example.com")
        XCTAssertEqual(shops.map(\.sites), [[Site(url: "https://shop.example.com")]])
        XCTAssertEqual(shops.map(\.username), ["hanako"])
        let secret = try await mac.vault.reveal(XCTUnwrap(shops.first).id, .secret)
        XCTAssertEqual(secret, "dummy-shop")

        // Again the same is no second item.
        _ = try await save(.save(new))
        XCTAssertTrue(isSaved())
        let still = try await macs("shop.example.com")
        XCTAssertEqual(still.count, 1)

        // Another password for the same account is up to the owner.
        let changed = typed("https://github.com/settings", "Hanako@example.com", "dummy-GitHub-new")
        let model = try await save(.save(changed))
        guard case .replace(let all) = model.step else { return XCTFail("\(model.step)") }
        XCTAssertEqual(all.map(\.title), ["GitHub"])
        model.keep(all[0])
        try await wait("the answer") { filled != nil }
        XCTAssertTrue(isSaved())
        let github = try await macs("GitHub")
        XCTAssertEqual(github.map(\.shelf.earlier.count), [1])
        XCTAssertEqual(github.first?.username, "hanako@example.com")
        let now = try await mac.vault.reveal(XCTUnwrap(github.first).id, .secret)
        XCTAssertEqual(now, "dummy-GitHub-new")

        // An app that belongs to no site.
        for visit in ["2", "3"] { _ = try await save(.save(.init(page: nil, name: "Example App", user: "hanako", password: "dummy-app", visit: visit))) }
        XCTAssertTrue(isSaved())
        let apps = try await macs("Example App")
        XCTAssertEqual(apps.map(\.sites), [[]])

        let key = PhoneVault.NewPasskey(site: "example.org", userName: "hanako", userHandle: Data([9]), excluded: [], algorithms: [-257, -7])
        _ = try await save(.create(key))
        guard case .created(_, let credential, let attestation) = filled else { return XCTFail("\(String(describing: filled))") }
        XCTAssertFalse(attestation.isEmpty)
        let hash = Data(count: 32)
        await mac.exchange()
        let onMac = try await mac.vault.passkeys(.init(site: "example.org", hash: hash, allowed: [credential]))
        XCTAssertEqual(onMac.map(\.user), ["hanako"])
        // The site knows it already, and wants no second one here.
        let refused = try await save(.create(.init(site: "example.org", userName: "hanako", userHandle: Data([9]), excluded: [credential], algorithms: [-7])))
        guard case .excluded = filled else { return XCTFail("\(refused.step)") }
        await mac.vault.close()
    }

    func testOneItemGoesToSomeoneElseAndComesBack() async throws {
        let (mac, other) = (try await mac(), try await mac())
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let phone = try await phone(of: mac, sync)
        XCTAssertEqual(sync.sharing?.people, [])

        // A code for a device is none for a person.
        await sync.meetPerson(try await mac.syncer.invite(.device, mac.me, mac.ask))
        XCTAssertNotNil(sync.problem)
        XCTAssertNil(sync.personDigits)
        mac.syncer.part(mac.me)

        let showing = Task { await sync.invitePerson() }
        try await wait("the code") { sync.personCode != nil }
        let theirs = try await other.syncer.join(.person, XCTUnwrap(sync.personCode), other.me, other.ask)
        await showing.value
        XCTAssertEqual(sync.personDigits, theirs)
        XCTAssertNil(sync.personCode)
        XCTAssertNil(sync.digits, "this is no device")

        // Nothing without the owner's face.
        let prove = sync.prove
        sync.prove = { _ in throw Latch.Shut.cancelled }
        let refused = await sync.keepPerson("Yuki")
        XCTAssertFalse(refused)
        XCTAssertNil(sync.problem, "they know that they said no")
        XCTAssertEqual(sync.personDigits, theirs, "and can try again")
        XCTAssertEqual(sync.sharing?.people, [])
        sync.prove = prove
        let kept = await sync.keepPerson(" Yuki ")
        XCTAssertTrue(kept)
        XCTAssertNil(sync.personDigits)
        XCTAssertEqual(sync.sharing?.people.map(\.name), ["Yuki"])
        _ = try await other.ask(.shareKeep, [.text("Hanako")])
        other.syncer.part(other.me)
        try await eventually("both have confirmed", mac, other, sync: sync) { sync.sharing?.people.first?.isIn == true }

        let person = try XCTUnwrap(sync.sharing?.people.first)
        let item = try XCTUnwrap(phone.items.first { $0.name == "Example Bank" })
        sync.prove = { _ in throw Latch.Shut.failed }
        let without = await sync.share(item, with: person, .reads, programs: false)
        XCTAssertFalse(without)
        XCTAssertNotNil(sync.problem)
        XCTAssertEqual(sync.sharing?.given(item.id), [])
        sync.prove = prove
        let shared = await sync.share(item, with: person, .reads, programs: false)
        XCTAssertTrue(shared)
        XCTAssertNil(sync.problem)
        XCTAssertEqual(sync.sharing?.given(item.id).map(\.role), [.reads])
        XCTAssertEqual(sync.sharing?.hasNothing(with: person), false)
        var there = 0
        for _ in 0..<200 where there < 5 {
            await other.exchange()
            sync.hurry()
            sync.tend()
            there = try await other.vault.items().count
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(there, 5, "their own four, and this one")

        // Taking it back asks nobody.
        sync.prove = { _ in throw Latch.Shut.failed }
        await sync.takeBack(try XCTUnwrap(sync.sharing?.given(item.id).first))
        XCTAssertNil(sync.problem)
        try await eventually("it is taken back", mac, other, sync: sync) { sync.sharing?.given(item.id).isEmpty == true }

        // A vault goes with what comes into it later.
        var name = SpaceName(nil, among: phone.spaces)
        name.new = "Work"
        await phone.name(name)
        let work = try XCTUnwrap(phone.spaces.last)
        XCTAssertTrue(phone.canShare(work))
        let refusedAgain = await sync.share(work, with: person, .reads, programs: false)
        XCTAssertFalse(refusedAgain)
        sync.prove = prove
        let whole = await sync.share(work, with: person, .reads, programs: false)
        XCTAssertTrue(whole)
        XCTAssertNil(sync.problem)
        XCTAssertEqual(sync.sharing?.given(work).map(\.role), [.reads])
        XCTAssertEqual(sync.sharing?.hasNothing(with: person), false)
        await phone.arrange(try XCTUnwrap(phone.items.first { $0.name == "GitHub" })) { $0.space = work.id }
        var arrived = false
        for _ in 0..<200 where !arrived {
            await other.exchange()
            sync.hurry()
            sync.tend()
            let (items, spaces) = (try await other.vault.items(), try await other.vault.spaces())
            arrived = spaces.last.map { s in s.isTheirs && s.name == "Work" && items.contains { $0.name == "GitHub" && $0.shelf.space == s.id } } == true
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(arrived)
        await sync.takeBack(try XCTUnwrap(sync.sharing?.given(work).first))
        XCTAssertNil(sync.problem)
        try await eventually("the vault is taken back", mac, other, sync: sync) { sync.sharing?.givenSpaces.isEmpty == true }
        await sync.forget(person)
        XCTAssertNil(sync.problem)
        XCTAssertEqual(sync.sharing?.people, [])
        XCTAssertEqual(phone.items.count, 4)

        phone.lock()
        XCTAssertNil(sync.sharing)
        await phone.closing?.value
        await mac.vault.close()
        await other.vault.close()
    }
}
