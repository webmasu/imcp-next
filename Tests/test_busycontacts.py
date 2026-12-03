import base64
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import plistlib
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

scripts = Path(__file__).resolve().parents[1] / "Scripts/busycontacts"
# The installed scripts import card_details from their own folder.
sys.path.insert(0, str(scripts))
import card_details  # noqa: E402


def load(name, filename):
    loader = importlib.machinery.SourceFileLoader(name, str(scripts / filename))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


busy = load("busycontacts", "imcp-busycontacts")
link = load("contact_link", "imcp-contact-link")


class BusyContactsTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.path = Path(root.name) / "BusyContacts.bsql"
        self.writer = sqlite3.connect(self.path)
        self.addCleanup(self.writer.close)
        self.writer.executescript("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE Z_PRIMARYKEY(Z_NAME, Z_ENT);
            INSERT INTO Z_PRIMARYKEY VALUES ('Contact',7),('Book',9),('FieldData',17);
            CREATE TABLE ZCOMMONDATA(Z_PK INTEGER PRIMARY KEY, Z_ENT, ZFIRSTNAME, ZMIDDLENAME, ZLASTNAME,
                       ZTITLE, ZLOCALTITLESEARCHTEXT, ZPARENTCONTAINERDIRECT);
            INSERT INTO ZCOMMONDATA VALUES(1,9,NULL,NULL,NULL,NULL,NULL,NULL),
                (2,7,NULL,NULL,NULL,NULL,NULL,1),(3,7,'Åsa',NULL,'Test',NULL,NULL,1),
                (4,7,'Åsa',NULL,'Test',NULL,NULL,1);
            ALTER TABLE ZCOMMONDATA ADD COLUMN ZTAGS;
            ALTER TABLE ZCOMMONDATA ADD COLUMN ZCONTENT;
            ALTER TABLE ZCOMMONDATA ADD COLUMN ZLOCALSEARCHTEXT;
            CREATE TABLE ZEXTRADATA(Z_PK INTEGER PRIMARY KEY, Z_ENT, ZPARENTOBJECT, ZFIELDTYPE, ZFIELDSTRING, ZFIELDSORT);
            INSERT INTO ZEXTRADATA VALUES(10,17,3,18,'+46 (70) 123-4567',0),(11,17,3,4,'example@invalid.test',1);
        """)
        self.writer.execute("ALTER TABLE ZEXTRADATA ADD COLUMN ZFIELDDICT")
        archive = {"$top": {"root": plistlib.UID(1)}, "$objects": ["$null", {"NSString": plistlib.UID(2)}, "Local book"]}
        self.writer.execute("UPDATE ZCOMMONDATA SET ZTITLE=? WHERE Z_PK=1",
                            (plistlib.dumps(archive, fmt=plistlib.FMT_BINARY),))
        self.writer.commit()

    def test_every_card_including_unnamed_and_duplicate_names(self):
        first = busy.read(self.path, {"limit": 2})
        self.assertEqual([row["id"] for row in first["contacts"]], [2, 3])
        self.assertEqual(first["contacts"][0]["addressBook"], "Local book")
        last = busy.read(self.path, {"limit": 2, "after": first["nextAfter"]})
        self.assertEqual([row["id"] for row in last["contacts"]], [4])
        self.assertIsNone(last["nextAfter"])

    def test_search_and_filtered_pagination(self):
        for query in ["46701234567", "EXAMPLE@INVALID", "A\u030asa"]:
            contacts = busy.read(self.path, {"query": query})["contacts"]
            self.assertEqual(contacts[0]["phones"], ["+46 (70) 123-4567"])
        first = busy.read(self.path, {"query": "åsa", "limit": 1})
        self.assertEqual(first["nextAfter"], 3)
        self.assertIsNone(busy.read(self.path, {"query": "åsa", "after": 3})["nextAfter"])
        self.assertEqual(busy.read(self.path, {"query": "%_"})["contacts"], [])

    def test_phone_search_matches_national_and_international_forms(self):
        self.writer.execute("INSERT INTO ZEXTRADATA VALUES (12,17,4,18,'070-123 45 68',0,NULL)")
        self.writer.commit()
        for field in ("phone", "all"):
            for query, card in [("070-123 45 67", 3), ("0701234567", 3), ("0046701234567", 3),
                                ("+46701234568", 4), ("+46 70 123 45 68", 4), ("701234568", 4)]:
                contacts = busy.read(self.path, {"query": query, "field": field})["contacts"]
                self.assertEqual([c["id"] for c in contacts], [card], (field, query))
            self.assertEqual(busy.read(self.path, {"query": "+46 70 123 45 69", "field": field})["contacts"], [])
        self.assertTrue(busy.same_number("46701234567", "+46 (0)70 123 45 67"))
        self.assertTrue(busy.same_number("0701234567", "+46 (0)70 123 45 67"))
        self.assertFalse(busy.same_number("0701234567", "+46 70 123 45 76"))
        # Numbers shorter than seven digits after the prefix need a literal digit match.
        self.assertFalse(busy.same_number("4681234", "08-1234"))

    def test_tags_and_extended_fields_can_be_combined(self):
        archive = {"$top": {"root": plistlib.UID(1)}, "$objects": ["$null", {"NS.objects": [plistlib.UID(2)]}, "Kund"]}
        self.writer.execute("UPDATE ZCOMMONDATA SET ZTAGS=? WHERE Z_PK=3", (plistlib.dumps(archive, fmt=plistlib.FMT_BINARY),))
        self.writer.executemany("INSERT INTO ZEXTRADATA VALUES (?,17,3,?,?,0,?)", [
            (12, 14, "Acme AB", None), (13, 19, "Projektör", None),
            (14, 0, None, '"city" = "Örebro";'), (15, 21, "https://example.invalid", None)])
        self.writer.commit()
        self.assertEqual(busy.read(self.path, {"listTags": True})["tags"], [{"name": "Kund", "contacts": 1}])
        for field, query in [("organization", "acme"), ("jobTitle", "projektör"), ("address", "örebro"), ("url", "example")]:
            page = busy.read(self.path, {"addressBook": "local book", "tag": "KUND", "field": field, "query": query})
            self.assertEqual([r["id"] for r in page["contacts"]], [3])
        self.assertFalse(busy.read(self.path, {"tag": "Kun", "query": "acme"})["contacts"])
        archive["$objects"][2] = "kund"
        self.writer.execute("UPDATE ZCOMMONDATA SET ZTAGS=? WHERE Z_PK=4", (plistlib.dumps(archive, fmt=plistlib.FMT_BINARY),))
        self.writer.commit()
        self.assertEqual(busy.read(self.path, {"listTags": True})["tags"], [{"name": "Kund", "contacts": 2}])

    def test_missing_database_is_not_created_and_invalid_input_fails(self):
        absent = self.path.with_name("absent")
        with self.assertRaises(sqlite3.Error):
            busy.read(absent, {})
        self.assertFalse(absent.exists())
        for args in ({"limit": 0}, {"after": True}, {"path": "other"}, {"query": 1}):
            with self.assertRaises(ValueError):
                busy.read(self.path, args)


def write(path, script, rows=()):
    db = sqlite3.connect(path)
    try:
        if rows:
            db.executemany(script, rows)
        else:
            db.executescript(script)
        db.commit()
    finally:
        db.close()


# busycontacts_update saves to the macOS card that resolve() names, so its guards decide which account is written.
class ContactLinkTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.data = Path(root.name) / "Data"
        (self.data / "Attachments").mkdir(parents=True)
        self.busy = self.data / "BusyContacts.bsql"
        write(self.busy, """
            CREATE TABLE Z_PRIMARYKEY(Z_NAME, Z_ENT);
            INSERT INTO Z_PRIMARYKEY VALUES ('Contact',7),('Book',9),('FieldData',17);
            CREATE TABLE ZCOMMONDATA(Z_PK INTEGER PRIMARY KEY, Z_ENT, Z_OPT, ZOBJECTINFO, ZPARENTCONTAINERDIRECT,
                                     ZCONTENT, ZTAGS);
            INSERT INTO ZCOMMONDATA VALUES (1,9,1,11,NULL,NULL,NULL),(2,7,3,12,1,NULL,NULL);
            CREATE TABLE ZSYNCABLEOBJECT(Z_PK INTEGER PRIMARY KEY, Z_OPT, ZUID, ZREMOTEOBJECT, ZPENDINGSYNC);
            INSERT INTO ZSYNCABLEOBJECT VALUES (11,1,'book',21,0),(12,4,'CARD-UID-1',22,0);
            CREATE TABLE ZREMOTEOBJECT(Z_PK INTEGER PRIMARY KEY, ZEDITURL, ZREMOTEID, ZTHEREMOTESERVICE);
            INSERT INTO ZREMOTEOBJECT VALUES (21,NULL,'/dav/Kontakter%20Jobb/',31),(22,'"etag-1"','card-1.vcf',31);
            CREATE TABLE ZCOMMONSERVICE(Z_PK INTEGER PRIMARY KEY, ZSERVICEENABLED);
            INSERT INTO ZCOMMONSERVICE VALUES (31,1),(32,1);
            CREATE TABLE ZEXTRADATA(Z_PK INTEGER PRIMARY KEY, Z_ENT, ZPARENTOBJECT, ZFIELDTYPE, ZFIELDLABELTYPE,
                                    ZFIELDLABEL, ZFIELDPREF, ZFIELDSTRING, ZFIELDDICT, ZFIELDSORT);
            INSERT INTO ZEXTRADATA VALUES (41,17,2,18,NULL,'mobile',1,'070-123 45 67',NULL,0);
            CREATE TABLE ZFILEATTACHMENTEXTRA(Z_PK INTEGER PRIMARY KEY, ZPARENTOBJECT, ZATTACHMENTTYPE, ZFILENAME,
                                              ZFILEURL, ZUID, Z_OPT);
        """)
        self.sources = Path(root.name) / "Sources"
        # The same imported UID can live in two accounts; only the collection tells them apart.
        self.apple("icloud", ("I1:ABPerson", "card-uid-1", "/dav/Kontakter Jobb/", "card-1.vcf", '"etag-1"', 1))
        self.apple("google", ("G1:ABPerson", "CARD-UID-1", "/google/default/", "card-1.vcf", '"etag-1"', 1))

    def apple(self, source, *rows):
        path = self.sources / source / "AddressBook-v22.abcddb"
        path.parent.mkdir(parents=True, exist_ok=True)
        write(path, """CREATE TABLE IF NOT EXISTS ZABCDRECORD(ZUNIQUEID, ZEXTERNALUUID, ZEXTERNALCOLLECTIONPATH,
                       ZEXTERNALFILENAME, ZEXTERNALMODIFICATIONTAG, ZSYNCSTATUS, Z_OPT DEFAULT 1)""")
        if rows:
            write(path, "INSERT INTO ZABCDRECORD(ZUNIQUEID, ZEXTERNALUUID, ZEXTERNALCOLLECTIONPATH, ZEXTERNALFILENAME,"
                        " ZEXTERNALMODIFICATIONTAG, ZSYNCSTATUS) VALUES (?,?,?,?,?,?)", rows)

    def resolve(self, include_photo=False, card_id=2):
        return link.resolve(card_id, busy_path=self.busy, sources=self.sources, include_photo=include_photo)

    def test_picks_the_card_in_the_same_account_collection(self):
        result = self.resolve()
        self.assertEqual((result["identifier"], result["uid"]), ("I1:ABPerson", "CARD-UID-1"))
        self.assertEqual(result["busyFields"][0]["value"], "070-123 45 67")
        self.assertEqual(self.resolve()["revision"], result["revision"])
        write(self.busy, "UPDATE ZREMOTEOBJECT SET ZREMOTEID='/google/default/' WHERE Z_PK=21")
        self.assertEqual(self.resolve()["identifier"], "G1:ABPerson")

    def test_refuses_ambiguous_unsynced_or_mismatched_cards(self):
        icloud, busy_db = "icloud/AddressBook-v22.abcddb", None
        cases = [
            (icloud, "INSERT INTO ZABCDRECORD SELECT 'I2:ABPerson',ZEXTERNALUUID,ZEXTERNALCOLLECTIONPATH,"
                     "ZEXTERNALFILENAME,ZEXTERNALMODIFICATIONTAG,ZSYNCSTATUS,Z_OPT FROM ZABCDRECORD", "No unique"),
            (icloud, "UPDATE ZABCDRECORD SET ZUNIQUEID='I1:ABGroup'", "No unique"),
            (icloud, "DELETE FROM ZABCDRECORD", "No unique"),
            (icloud, "UPDATE ZABCDRECORD SET ZSYNCSTATUS=2", "synced state"),
            (icloud, "UPDATE ZABCDRECORD SET ZEXTERNALMODIFICATIONTAG='\"etag-2\"'", "different server revisions"),
            (icloud, "UPDATE ZABCDRECORD SET ZEXTERNALFILENAME='card-2.vcf'", "different server revisions"),
            (busy_db, "UPDATE ZSYNCABLEOBJECT SET ZPENDINGSYNC=1 WHERE Z_PK=12", "pending changes"),
            (busy_db, "UPDATE ZSYNCABLEOBJECT SET ZPENDINGSYNC=1 WHERE Z_PK=11", "pending changes"),
            (busy_db, "UPDATE ZREMOTEOBJECT SET ZEDITURL=NULL WHERE Z_PK=22", "no active shared account"),
            (busy_db, "UPDATE ZCOMMONSERVICE SET ZSERVICEENABLED=0", "no active shared account"),
            (busy_db, "UPDATE ZREMOTEOBJECT SET ZTHEREMOTESERVICE=32 WHERE Z_PK=21", "no active shared account"),
        ]
        for source, change, message in cases:
            with self.subTest(change=change):
                self.setUp()
                write(self.sources / source if source else self.busy, change)
                with self.assertRaisesRegex(ValueError, message):
                    self.resolve()
        for card_id in (0, True, "2", 9):
            with self.assertRaises(ValueError):
                self.resolve(card_id=card_id)

    def add_photo(self, filename="photo.jpg", url=None, uid="P1"):
        write(self.busy, "DELETE FROM ZFILEATTACHMENTEXTRA")
        write(self.busy, "INSERT INTO ZFILEATTACHMENTEXTRA VALUES (51,2,1,?,?,?,1)", [(filename, url, uid)])

    def test_photo_is_read_on_request_and_never_changes_the_revision(self):
        cached = self.data / "Attachments/photo-P1.jpg"
        cached.write_bytes(b"\xff\xd8 first")
        self.add_photo()
        plain, embedded = self.resolve(), self.resolve(include_photo=True)
        self.assertTrue(plain["hasBusyPhoto"])
        self.assertNotIn("photo", plain)
        self.assertEqual(base64.b64decode(embedded["photo"]), b"\xff\xd8 first")
        # busycontacts_update reads without the photo, so both revisions must agree.
        self.assertEqual(plain["revision"], embedded["revision"])
        cached.write_bytes(b"\xff\xd8 second photo")
        self.assertNotEqual(self.resolve()["revision"], plain["revision"])
        with mock.patch.object(card_details, "MAX_PHOTO", 4), self.assertRaisesRegex(ValueError, "exceeds"):
            self.resolve(include_photo=True)
        write(self.busy, "INSERT INTO ZFILEATTACHMENTEXTRA VALUES (52,2,1,'b.jpg',NULL,'P2',1)")
        with self.assertRaisesRegex(ValueError, "Multiple"):
            self.resolve()

    def test_photo_is_never_read_outside_attachments(self):
        secret = self.data / "secret.jpg"
        secret.write_bytes(b"secret")
        os.symlink(secret, self.data / "Attachments/photo-P1.jpg")
        for filename, url in [("photo.jpg", None), ("../secret.jpg", None), (None, "x://../secret.jpg"),
                              (None, "x://.."), (None, "file:///../secret.jpg")]:
            with self.subTest(filename=filename, url=url):
                self.add_photo(filename, url)
                result = self.resolve(include_photo=True)
                self.assertTrue(result["hasBusyPhoto"])
                self.assertNotIn("photo", result)


if __name__ == "__main__":
    unittest.main()
