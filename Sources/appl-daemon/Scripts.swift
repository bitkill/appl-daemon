// JXA script bodies — one `main(a)` per tool. `a` is the parsed JSON args.
// These run on the Mac via osascript; a and app objects are Apple-event bridges.

// MARK: Reminders

let remindersListsScript = """
function main(a) {
    const Rem = Application('Reminders');
    return Rem.lists().map(function(l) {
        return { id: l.id(), name: l.name(), count: l.reminders().length };
    });
}
"""

let remindersListScript = """
function main(a) {
    const Rem = Application('Reminders');
    let lists = Rem.lists();
    if (a.list) {
        lists = lists.filter(function(l){ return l.name() === a.list; });
        if (!lists.length) err('No Reminders list named: ' + a.list);
    }
    const out = [];
    for (const l of lists) {
        for (const r of l.reminders()) {
            const done = r.completed();
            if (done && !a.include_completed) continue;
            out.push({
                list: l.name(),
                id: r.id(),
                name: r.name(),
                completed: done,
                due_date: iso(r.dueDate()),
                notes: r.body() || ''
            });
        }
    }
    return out;
}
"""

let remindersAddScript = """
function main(a) {
    if (!a.title) err('title is required');
    const Rem = Application('Reminders');
    let lst;
    if (a.list) {
        const m = Rem.lists().filter(function(l){ return l.name() === a.list; });
        if (!m.length) err('No Reminders list named: ' + a.list);
        lst = m[0];
    } else {
        lst = Rem.defaultList();
    }
    const r = Rem.Reminder({name: a.title});
    if (a.notes) r.body = a.notes;
    if (a.due_date) r.dueDate = new Date(a.due_date);
    lst.reminders.push(r);
    return { ok: true, id: r.id(), name: r.name(), list: lst.name() };
}
"""

let remindersCompleteScript = """
function main(a) {
    if (!a.title) err('title is required');
    const Rem = Application('Reminders');
    let lists = a.list ? Rem.lists().filter(function(l){ return l.name() === a.list; }) : Rem.lists();
    if (!lists.length) err('No Reminders list named: ' + a.list);
    const needle = String(a.title).toLowerCase();
    const hits = [];
    for (const l of lists) {
        for (const r of l.reminders()) {
            if (!r.completed() && r.name().toLowerCase().indexOf(needle) !== -1) hits.push([l, r]);
        }
    }
    if (!hits.length) return { ok: false, completed: 0, error: 'No open reminder matching: ' + a.title };
    for (const [l, r] of hits) r.completed = true;
    return { ok: true, completed: hits.length, list: hits[0][0].name(), names: hits.map(function(h){ return h[1].name(); }) };
}
"""

let remindersDeleteScript = """
function main(a) {
    if (!a.title) err('title is required');
    const Rem = Application('Reminders');
    let lists = a.list ? Rem.lists().filter(function(l){ return l.name() === a.list; }) : Rem.lists();
    if (!lists.length) err('No Reminders list named: ' + a.list);
    const needle = String(a.title).toLowerCase();
    const hits = [];
    for (const l of lists) {
        for (const r of l.reminders()) {
            if (r.name().toLowerCase().indexOf(needle) !== -1) hits.push(r);
        }
    }
    if (!hits.length) return { ok: false, deleted: 0, error: 'No reminder matching: ' + a.title };
    for (const r of hits) Rem.delete(r);
    return { ok: true, deleted: hits.length, names: hits.map(function(r){ return r.name(); }) };
}
"""

// MARK: Notes

let notesFoldersScript = """
function main(a) {
    const Notes = Application('Notes');
    return Notes.folders().map(function(f) {
        return { id: f.id(), name: f.name(), count: f.notes().length };
    });
}
"""

let notesListScript = """
function main(a) {
    const Notes = Application('Notes');
    const limit = a.limit || 20;
    let folders = Notes.folders();
    if (a.folder) {
        folders = folders.filter(function(f){ return f.name() === a.folder; });
        if (!folders.length) err('No Notes folder named: ' + a.folder);
    }
    let notes = [];
    for (const f of folders) {
        for (const n of f.notes()) notes.push([f, n]);
    }
    const q = a.search ? String(a.search).toLowerCase() : null;
    if (q) {
        notes = notes.filter(function(fn) {
            const n = fn[1];
            return n.name().toLowerCase().indexOf(q) !== -1 ||
                   String(n.plaintext()).toLowerCase().indexOf(q) !== -1;
        });
    }
    notes.sort(function(x, y) { return y[1].modificationDate() - x[1].modificationDate(); });
    notes = notes.slice(0, limit);
    return notes.map(function(fn) {
        const f = fn[0], n = fn[1];
        const text = String(n.plaintext() || '');
        return {
            folder: f.name(),
            id: n.id(),
            name: n.name(),
            created: iso(n.creationDate()),
            modified: iso(n.modificationDate()),
            preview: text.slice(0, 400)
        };
    });
}
"""

let notesCreateScript = """
function main(a) {
    if (!a.title) err('title is required');
    const Notes = Application('Notes');
    let dest;
    if (a.folder) {
        const m = Notes.folders().filter(function(f){ return f.name() === a.folder; });
        if (!m.length) err('No Notes folder named: ' + a.folder);
        dest = m[0];
    } else {
        dest = Notes.folders()[0];
    }
    const note = Notes.Note({name: a.title, body: textToHtml(a.body || '')});
    dest.notes.push(note);
    return { ok: true, id: note.id(), name: note.name(), folder: dest.name() };
}
"""

let notesAppendScript = """
function main(a) {
    if (!a.note) err('note (id or title substring) is required');
    const Notes = Application('Notes');
    let note = null;
    const needle = String(a.note).toLowerCase();
    for (const f of Notes.folders()) {
        for (const n of f.notes()) {
            if (String(n.id()) === String(a.note) ||
                n.name().toLowerCase().indexOf(needle) !== -1) { note = n; break; }
        }
        if (note) break;
    }
    if (!note) err('No note matching: ' + a.note);
    note.body = String(note.body() || '') + textToHtml(a.text || '');
    return { ok: true, name: note.name() };
}
"""

let notesDeleteScript = """
function main(a) {
    if (!a.note) err('note (id or title substring) is required');
    const Notes = Application('Notes');
    let note = null;
    const needle = String(a.note).toLowerCase();
    for (const f of Notes.folders()) {
        for (const n of f.notes()) {
            if (String(n.id()) === String(a.note) ||
                n.name().toLowerCase().indexOf(needle) !== -1) { note = n; break; }
        }
        if (note) break;
    }
    if (!note) err('No note matching: ' + a.note);
    const name = note.name();
    Notes.delete(note);
    return { ok: true, deleted: name };
}
"""

// MARK: Calendar

let calendarCalendarsScript = """
function main(a) {
    const Cal = Application('Calendar');
    return Cal.calendars().map(function(c) {
        return { name: c.name(), writable: c.writable() };
    });
}
"""

let calendarEventsScript = """
function main(a) {
    // Calendar scripting is the flakiest of the Apple apps: individual
    // calendars and individual properties can raise errors (-1743 et al.)
    // and enumerating every event is slow. So: guard everything per calendar
    // and per property, stop a calendar once events pass `to`, and keep an
    // overall time budget so this tool can never wedge a call.
    const Cal = Application('Calendar');
    const from = a.from ? new Date(a.from) : new Date(Date.now() - 86400000);
    const to = a.to ? new Date(a.to) : new Date(Date.now() + 7 * 86400000);
    const budgetMs = 45000;
    const started = Date.now();
    const read = function(fn, fallback) { try { return fn(); } catch (x) { return fallback; } };
    let cals = Cal.calendars();
    if (a.calendar) {
        cals = cals.filter(function(c){ return c.name() === a.calendar; });
        if (!cals.length) err('No calendar named: ' + a.calendar);
    }
    const out = [];
    const skipped = [];
    let truncated = false;
    for (const c of cals) {
        if (Date.now() - started > budgetMs) { truncated = true; break; }
        let name = read(function(){ return c.name(); }, '?');
        let events;
        try { events = c.events(); } catch (e) { skipped.push(name + ' (events: ' + e.message + ')'); continue; }
        for (const e of events) {
            const s = read(function(){ return e.startDate(); }, null);
            if (!s) continue;
            // Calendar lists events in ascending start order; once we are past
            // the window the rest of this calendar is out of range too.
            if (s > to) break;
            if (s < from) continue;
            out.push({
                id: read(function(){ return e.id(); }, null),
                calendar: name,
                title: read(function(){ return e.summary(); }, ''),
                start: iso(s),
                end: iso(read(function(){ return e.endDate(); }, null)),
                all_day: read(function(){ return e.alldayEvent(); }, 'no') === 'yes',
                location: read(function(){ return e.location(); }, '') || '',
                notes: read(function(){ return e.description(); }, '') || ''
            });
        }
    }
    out.sort(function(x, y){ return x.start < y.start ? -1 : 1; });
    const result = { events: out.slice(0, 200), count: out.length };
    if (skipped.length) result.skipped_calendars = skipped;
    if (truncated) result.truncated = 'time budget reached — narrow the from/to range';
    return result;
}
"""

let calendarCreateScript = """
function main(a) {
    if (!a.title) err('title is required');
    if (!a.start) err('start (ISO-8601) is required');
    if (!a.end) err('end (ISO-8601) is required');
    const Cal = Application('Calendar');
    let cal;
    if (a.calendar) {
        const m = Cal.calendars().filter(function(c){ return c.name() === a.calendar; });
        if (!m.length) err('No calendar named: ' + a.calendar);
        cal = m[0];
    } else {
        cal = Cal.calendars()[0];
    }
    const ev = Cal.Event({
        summary: a.title,
        startDate: new Date(a.start),
        endDate: new Date(a.end),
        location: a.location || '',
        description: a.notes || '',
        alldayEvent: a.all_day ? 'yes' : 'no'
    });
    cal.events.push(ev);
    return { ok: true, id: (function(){ try { return ev.id(); } catch(x) { return null; } })(), title: ev.summary(), calendar: cal.name() };
}
"""

let calendarDeleteScript = """
function main(a) {
    if (!a.title) err('title is required');
    const Cal = Application('Calendar');
    let cals = Cal.calendars();
    if (a.calendar) {
        cals = cals.filter(function(c){ return c.name() === a.calendar; });
        if (!cals.length) err('No calendar named: ' + a.calendar);
    }
    const needle = String(a.title).toLowerCase();
    const hits = [];
    for (const c of cals) {
        for (const e of c.events()) {
            if (e.summary().toLowerCase().indexOf(needle) === -1) continue;
            if (a.start) {
                const s = e.startDate();
                const target = new Date(a.start);
                const day = 86400000;
                if (Math.abs(s - target) > day) continue;
            }
            hits.push([c, e]);
        }
    }
    if (!hits.length) return { ok: false, deleted: 0, error: 'No event matching: ' + a.title };
    for (const [c, e] of hits) Cal.delete(e);
    return { ok: true, deleted: hits.length, names: hits.map(function(h){ return h[0].name() + ': ' + h[1].summary(); }) };
}
"""

// MARK: Messages

let messagesChatsScript = """
function main(a) {
    const Msgs = Application('Messages');
    const limit = a.limit || 20;
    return Msgs.chats().slice(0, limit).map(function(c) {
        let participants = [];
        try { participants = c.participants().map(function(p){ return p.name(); }); } catch (e) {}
        return { id: c.id(), name: c.name(), participants: participants };
    });
}
"""

let messagesReadScript = """
function main(a) {
    if (!a.chat) err('chat (id, chat name, or participant phone/name) is required');
    const Msgs = Application('Messages');
    const limit = a.limit || 20;
    const needle = String(a.chat).toLowerCase();
    let chat = null;
    const chats = Msgs.chats();
    for (const c of chats) {
        if (String(c.id()) === String(a.chat) || c.name() === a.chat) { chat = c; break; }
        let names = [];
        try { names = c.participants().map(function(p){ return p.name(); }); } catch (e) {}
        if (names.some(function(n){ return n === a.chat || n.indexOf(needle) !== -1; })) { chat = c; break; }
    }
    if (!chat) err('No chat matching: ' + a.chat);
    const msgs = chat.messages().map(function(m) {
        let sender = '';
        try { sender = m.sender().name(); } catch (e) {}
        return { text: m.text(), date: iso(m.date()), from: sender };
    });
    msgs.sort(function(x, y){ return x.date < y.date ? -1 : 1; });
    return { chat: chat.name(), messages: msgs.slice(-limit) };
}
"""

let messagesSendScript = """
function main(a) {
    if (!a.to) err('to (phone number or chat participant) is required');
    if (!a.text) err('text is required');
    const Msgs = Application('Messages');
    let chat = null;
    const chats = Msgs.chats();
    for (const c of chats) {
        if (c.name() === a.to) { chat = c; break; }
        let names = [];
        try { names = c.participants().map(function(p){ return p.name(); }); } catch (e) {}
        if (names.indexOf(a.to) !== -1) { chat = c; break; }
    }
    if (chat) {
        Msgs.send(a.text, {to: chat});
        return { ok: true, chat: chat.name(), to: a.to };
    }
    // No existing chat: send to a buddy over iMessage.
    const im = Msgs.services().filter(function(s){ return s.serviceType() === 'iMessage'; });
    const svc = im.length ? im[0] : Msgs.services()[0];
    if (!svc) err('Messages has no service configured');
    const buddy = svc.buddies.byName(a.to)();
    Msgs.send(a.text, {to: buddy});
    return { ok: true, to: a.to, service: svc.name() };
}
"""

// MARK: Mail

let mailUnreadScript = """
function main(a) {
    const Mail = Application('Mail');
    const limit = a.limit || 20;
    const out = [];
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            if (mb.name() !== 'INBOX') continue;
            const unread = mb.messages.whose({readStatus: false})();
            for (const m of unread.slice(0, limit)) {
                out.push({
                    account: acc.name(),
                    mailbox: mb.name(),
                    id: m.id(),
                    subject: m.subject(),
                    sender: m.sender(),
                    date_received: iso(m.dateReceived())
                });
            }
            if (out.length >= limit) return out.slice(0, limit);
        }
    }
    return out;
}
"""

let mailReadScript = """
function main(a) {
    if (!a.message_id) err('message_id is required');
    const Mail = Application('Mail');
    const wanted = Number(a.message_id);
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            const hits = mb.messages.whose({id: wanted})();
            if (!hits.length) continue;
            const m = hits[0];
            return {
                id: m.id(),
                subject: m.subject(),
                sender: m.sender(),
                date_received: iso(m.dateReceived()),
                read: m.readStatus(),
                mailbox: mb.name(),
                account: acc.name(),
                content: String(m.content())
            };
        }
    }
    err('No message with id ' + a.message_id);
}
"""

let mailSearchScript = """
function main(a) {
    if (!a.query) err('query is required');
    const Mail = Application('Mail');
    const limit = a.limit || 20;
    const out = [];
    for (const acc of Mail.accounts()) {
        for (const mb of acc.mailboxes()) {
            if (mb.name() !== 'INBOX') continue;
            const hits = mb.messages.whose({subject: {_contains: a.query}})();
            for (const m of hits.slice(0, limit)) {
                out.push({
                    id: m.id(),
                    mailbox: mb.name(),
                    account: acc.name(),
                    subject: m.subject(),
                    sender: m.sender(),
                    date_received: iso(m.dateReceived())
                });
            }
        }
    }
    return out.slice(0, limit);
}
"""

let mailSendScript = """
function main(a) {
    if (!a.to) err('to (email address) is required');
    if (!a.subject) err('subject is required');
    const Mail = Application('Mail');
    const msg = Mail.OutgoingMessage().make();
    msg.subject = a.subject;
    msg.content = a.body || '';
    msg.toRecipients.push(Mail.ToRecipient({address: a.to}));
    Mail.send(msg);
    return { ok: true, to: a.to, subject: a.subject };
}
"""

// MARK: Escape hatch

let appleRunScript = """
function main(a) {
    if (!a.javascript) err('javascript is required');
    const fn = new Function('a', 'esc', 'textToHtml', 'iso', a.javascript);
    const r = fn(a.args || {}, esc, textToHtml, iso);
    return (r === undefined) ? { ok: true } : r;
}
"""
