import 'dart:convert';
import 'dart:io';

import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/data_fetch.dart';
import 'package:dictionarylib/entry_loader.dart';
import 'package:dictionarylib/entry_types.dart';
import 'package:dictionarylib/entry_list_categories.dart';
import 'package:dictionarylib/globals.dart';
import 'package:http/http.dart' as http;

import 'entries_types.dart';
import 'globals.dart';

// Media + the DB dump are served from the Cloudflare R2 mirror at cdn. (see
// dictionary_backend: R2_MIRRORS / the slsl-dump worker). This is the sole
// origin — the old storage.googleapis.com/slsl-media-bucket fallback was
// removed when we migrated off GCS + Google Cloud CDN.
const String DATA_URL_PREFIX_CDN = "https://cdn.srilankansignlanguage.org";

String buildUrl(String path) {
  return "$DATA_URL_PREFIX_CDN/$path";
}

/// Parses the dictionary dump into entries.
///
/// Top-level and working from its argument alone, because the app runs it on
/// a background isolate (see EntryLoader.backgroundEntriesParser), where every
/// global is a fresh, unset copy: nothing here may read sharedPreferences,
/// mediaBaseUrls or any other global. Media stays as the filenames in the
/// dump; they are resolved against mediaBaseUrls when a video is opened.
Set<Entry> parseEntriesData(String data) {
  dynamic entriesJson = json.decode(data);
  Set<Entry> entries = {};
  for (dynamic entryData in entriesJson["data"]) {
    entries.add(MyEntry.fromJson(entryData));
  }
  return entries;
}

class MyEntryLoader extends EntryLoader {
  final Uri dumpFileUrl;

  /// Injectable for tests; null means fetchWithProgress creates (and closes)
  /// its own client per request.
  final http.Client? client;

  MyEntryLoader({required this.dumpFileUrl, this.client});

  @override
  Future<NewData?> downloadNewData(
    int currentVersion,
    bool forceDownload, {
    Duration requestTimeout = kDataFetchTimeout,
  }) async {
    // Previously we used to check if we needed to download the data again by
    // making two requests. First we'd make one request for just the headers, in
    // which we check the value of the Last-Modified header. If that time was
    // newer than the time we last downloaded the data, we'd make a second
    // request to actually download the data. This is not necessary if you're
    // downloading the data from a server that supports the If-Modified-Since
    // header. With this, we can just make a single request in which we say the
    // the data must be newer than the given time. If it is, we'll get a 200
    // containing the data. If not, we'll get a 304 with no body.
    Map<String, String> headers = {};
    // If forceDownload is true we don't include the header so we'll download
    // the new data unconditionally.
    if (!forceDownload) {
      headers = {
        "If-Modified-Since": convertUnixTimeToHttpDate(currentVersion),
      };
    }
    // Bounded per request (headers + body-stall — NOT a whole-request timeout,
    // which would kill a slow-but-alive download of the ~16mb dump), with
    // progress reported for the cold-start loading screen.
    reportDownloadStatus(
      DictionaryDownloadStatus(
        stage: DictionaryDownloadStage.checking,
        url: dumpFileUrl,
      ),
    );
    DataFetchResult response = await fetchWithProgress(
      dumpFileUrl,
      headers: headers,
      client: client,
      headersTimeout: requestTimeout,
      stallTimeout: requestTimeout,
      onProgress: (receivedBytes, totalBytes) => reportDownloadStatus(
        DictionaryDownloadStatus(
          stage: DictionaryDownloadStage.downloading,
          url: dumpFileUrl,
          receivedBytes: receivedBytes,
          totalBytes: totalBytes,
        ),
      ),
    );

    if (response.statusCode == 304) {
      return null;
    }

    if (response.statusCode != 200) {
      throw Exception(
        "Failed to download dictionary data: ${response.statusCode}: ${response.body}",
      );
    }

    // At this point we know we got a 200, we can look at the body of the response.
    String newData = response.body;

    // Take note of when this data was last modified, as unix seconds. Prod
    // (GCS / the CDN) sends a Last-Modified header; a local dev backend's
    // dynamic /dump endpoint doesn't, in which case we treat "now" as the
    // version so the data is always considered fresh. Don't route the fallback
    // through HttpDate.parse — an epoch-millis string isn't a valid HTTP date,
    // so that throws "Invalid HTTP date".
    final lastModified = response.headers['last-modified'];
    int newVersion = lastModified != null
        ? HttpDate.parse(lastModified).millisecondsSinceEpoch ~/ 1000
        : DateTime.now().millisecondsSinceEpoch ~/ 1000;

    return NewData(newData, currentVersion, newVersion);
  }

  @override
  Set<Entry> loadEntriesInner(String data) => parseEntriesData(data);

  @override
  EntriesParser get backgroundEntriesParser => parseEntriesData;

  @override
  setEntriesGlobal(Set<Entry> entries) {
    super.setEntriesGlobal(entries);

    // The super function handled updating the global entries keyed by English
    // but we have to update the Sinhala and Tamil entries ourselves.
    printAndLog("Updating keyed entriesGlobal variants");
    for (Entry e in entriesGlobal) {
      var phrase = e.getPhrase(LOCALE_SINHALA);
      if (phrase != null) {
        keyedBySinhalaEntriesGlobal[phrase] = e;
      }
      var phraseTamil = e.getPhrase(LOCALE_TAMIL);
      if (phraseTamil != null) {
        keyedByTamilEntriesGlobal[phraseTamil] = e;
      }
    }
    printAndLog("Updated keyed entriesGlobal for Sinhala and Tamil");

    // Update the entry list manager that is based on category.
    communityEntryListManager = CategoryEntryListManager.fromStartup();
    printAndLog("Built community entry list manager");
  }
}
