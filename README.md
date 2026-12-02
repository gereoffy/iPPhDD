# iPhone Fotók

macOS 15-ös alkalmazás az iPhone-on lévő fotók és videók böngészéséhez, letöltéséhez
és a telefonról való kijelölt törléséhez – úgy, hogy az **EXIF/GPS adatok és a kedvenc
(szívecskés) jelölés is megmaradjon**.

## Fordítás és indítás

```bash
./build.sh            # → build/iPhone Fotók.app
./build.sh install    # → ugyanez, és bemásolja az /Applications mappába
```

Kell hozzá: Xcode (vagy a Command Line Tools) Swift 6 fordítóval. Külső függőség nincs.
Ha van „Apple Development” aláíró tanúsítványod, a `build.sh` azzal írja alá a programot,
így a macOS az engedélyeket újrafordítás után is megjegyzi.

Az ikont a `Resources/make-icon.swift` rajzolja (`Resources/AppIcon-1024.png`); ha ezt a PNG-t
lecseréled, a `build.sh` a következő fordításkor elkészíti belőle az `AppIcon.icns`-t.

## Használat

1. Csatlakoztasd az iPhone-t USB-kábellel, oldd fel, és ha kéri, nyomj a „Megbízom” gombra.
2. Az első indításkor a program beolvassa a teljes fotólistát (90 ezer elemnél kb. 20 mp),
   utána ezt helyben tárolja; a későbbi indításoknál ~1 mp alatt frissít.
3. Kijelölés: kattintás (be/ki), Shift+kattintás (tartomány), ⌘A (minden látható), ⌘D (semmi),
   hónapok fejlécén „Mind kijelölése”. Szűrés típusra és évre a felső sávban; a hónapfejléc
   ‹ › gombjai az előző/következő hónapra ugranak (évszűrőnél az év szélén évet is váltanak).
   **S – sorozat kijelölése:** az utoljára kijelölt kép utáni (régebbi) képet mindig kijelöli,
   majd addig halad tovább, amíg két egymást követő kép között legfeljebb 1 perc telik el.
   Ha egy nagyobb szünetnél megáll, a következő S átlépi a szünetet, és folytatja.
4. **Letöltés**: a kijelölt elemek a célmappába kerülnek (alapértelmezés: `~/Pictures/iPhone/ÉÉÉÉ/ÉÉÉÉ-HH`).
5. **Törlés a telefonról**: a **kedvencek a telefonon maradnak** (alapbeállítás; ha ki vannak jelölve,
   akkor is kimaradnak – a program törlés előtt frissen le is kérdezi őket a telefonról), és
   alapértelmezés szerint csak az ellenőrzötten letöltött elemek
   törölhetők (a fájlnak a helyén kell lennie a rögzített mérettel). Ez a Beállításokban kikapcsolható.

A „Frissítés” gomb gyors frissítést végez (új képek, kedvencek, törlések); a melletti nyílból
érhető el a **Teljes szinkronizálás** (ritkán kell, pl. ha a telefonon utólag módosítottál helyadatot).

## Mit kap a letöltött fájl?

- **Az eredeti fájlt bájtra pontosan** (HEIC/JPG/MOV, konvertálás nélkül) – benne az összes
  EXIF-adattal, GPS-szel, Apple MakerNote-tal, HDR-segédképpel.
- Live Photo esetén a hozzá tartozó `.MOV` videót is.
- Szerkesztett képnél a szerkesztett változatot is `IMG_E1234.JPG` néven (mint az Image Capture).
- **Kedvenceknél:**
  - 5 csillagos értékelés (`XMP Rating = 5`) kerül a fájlba – ezt látja a Lightroom, Bridge,
    digiKam, XnView, Windows Intéző stb. A kép nem tömörítődik újra: csak a metaadat-blokk
    bővül, és a program ellenőrzi, hogy semmi nem veszett el. Ha ez nem garantálható,
    a fájl érintetlen marad, és mellé `IMG_1234.xmp` oldalfájl készül.
  - „Kedvenc” Finder-címke (a címke neve a Beállításokban módosítható).
  - Önálló videóknál az értékelés `.xmp` oldalfájlba kerül.
- Ha a fájlban nincs GPS, de a telefon Fotók-adatbázisában van (pl. utólag adtál meg helyet),
  a program beírja a fájlba.
- A fájl dátuma a fotó készítési ideje lesz.

## Hogyan működik?

- **Lista, bélyegképek, letöltés:** az Apple saját, macOS-be épített `MobileDevice.framework`-jén
  keresztül (AFC) közvetlenül a telefon fájljait olvassa. A telefon `Photos.sqlite`
  adatbázisát (nálad 3,7 GB) nem másolja le: egy saját SQLite VFS csak a szükséges lapokat
  kéri le, igény szerint. Ebből derül ki a kedvenc-jelölés, a hely, a szerkesztés és a Live Photo.
- **Törlés:** az Apple hivatalos ImageCaptureCore (PTP) felületén, ugyanúgy, mint az Image
  Capture, így a telefon Fotók-könyvtára rendben marad. Ehhez a telefon a háttérben elkészíti
  a saját PTP-listáját; amíg ez tart, az alsó sáv „Törlés előkészítése…” feliratot mutat.
  A PTP-elemeket a fotó egyedi azonosítója (UUID) alapján párosítja – nem fájlnév szerint, mert
  az `IMG_1234` nevek évente ismétlődnek –, és törlés előtt a fájlnevet vagy a pontos méretet
  is ellenőrzi.
- A telefonra **soha nem ír** a program, csak a PTP-törlést kéri.

## Fájlok

| Hely | Tartalom |
|---|---|
| `~/Library/Caches/iPhoneFotok/lista-<UDID>.json` | a fotólista helyi gyorsítótára (törölhető) |
| `~/Library/Application Support/iPhoneFotok/letoltve-<UDID>.json` | mit hova töltöttél le (a törlés ellenőrzéséhez) |
| `~/Library/Logs/iPhoneFotok.log` | napló |

## Ismert korlátok

- A csak iCloudban lévő („Optimalizált tárhely”) elemek nem jelennek meg; ezek a telefonon
  sincsenek meg eredetiben.
- A `MobileDevice.framework` privát Apple-keretrendszer; egy jövőbeli macOS-frissítés
  elvileg megváltoztathatja.
- iOS a PTP-kapcsolat (törlés) megnyitásakor kérheti, hogy oldd fel a telefont / engedélyezd a hozzáférést.
- **A törlés végleges:** a PTP-n át törölt elemek nem kerülnek a telefon „Nemrég törölt” albumába.
  Ezért alapból csak az ellenőrzötten letöltött elemek törölhetők.

## Hibaelhárítás

**„Törlés nem elérhető: húzd ki és dugd vissza…”** – a telefon nem nyitott PTP-munkamenetet, mert
egy másik program fogja (Image Capture, Fotók), vagy beragadt egy rendszer-segédfolyamat. Zárd be a
többi fotós programot; ha ez sem segít, Terminálban:

```
killall mscamerad-xpc
```

(Ez az ImageCaptureCore igény szerint induló kiszolgálója, biztonságosan leállítható.)
