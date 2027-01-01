package Plugins::ListeningHistory::Sources;

# Two jobs, both about crossing between LMS and the stored history:
#
#   describe()      what is playing right now, as the fields an entry needs — source, names,
#                   artwork, the album key that groups back-to-back tracks, and the reference
#                   that plays it again — or why it is not recorded (no title, a service error
#                   answer, a Radio Paradise station break or DJ talk).
#   resolveTracks() a stored album entry back into playable tracks.
#   libraryAlbum()  a library entry's album found again after a rescan, retag or move, its names
#                   following the library's; sweepTick() runs every library entry through it
#                   after each rescan.
#
# The per-service replay code is COPIED from Listen Later's Sources.pm, not shared: a
# sibling plugin cannot be `use`d (its package only resolves where it is installed), and a
# runtime dependency on another plugin being present would make this one's rows unplayable
# whenever it is not. Each copied piece names its origin so the two can be compared.

use strict;
use warnings;

use Slim::Control::XMLBrowser;
use Slim::Utils::Log;
use Slim::Utils::Timers;

my $log = logger('plugin.listeninghistory');

# Qobuz album id -> its release type, for this server run (fetchReleaseType).
my %QOBUZ_TYPE;

# The streaming services, by url scheme: the plugin and its call that returns an album's tracks, and
# how it wants the album id (the wrong form returns an empty album, not an error). Bandcamp's needs
# the album page's address, which a playing track does not give.
my %SERVICE = (
    qobuz    => ['Plugins::Qobuz::Plugin',  'QobuzGetTracks', sub { { album_id => $_[0] } }],
    tidal    => ['Plugins::TIDAL::Plugin',  'getAlbum',       sub { { id => $_[0] } }],
    deezer   => ['Plugins::Deezer::Plugin', 'getAlbum',       sub { { id => $_[0] } }],
    spotify  => ['Plugins::Spotty::OPML',   'album',          sub { { uri => "spotify:album:$_[0]" } }],
    bandcamp => [],
);

# How a source is written in a row's subtitle and the By service menu, where ucfirst would
# read wrongly. Each label names ONE kind of thing: Deezer podcast episodes are not "Deezer"
# (that is the music service's row), and a plain web stream is not "Http". Sources that share
# a label are merged into one By service row (Browse::_services).
my %SOURCE_LABEL = (
    library       => 'Library',
    tidal         => 'TIDAL',
    deezerpodcast => 'Deezer podcasts',
    http          => 'Web stream',
    https         => 'Web stream',
    radio         => 'Radio',
);

sub sourceLabel {
    my ($source) = @_;
    return '' unless defined $source && length $source;
    return $SOURCE_LABEL{$source} || ucfirst($source);
}

# Material draws a row's service badge from the part of its `extid` before the first ':', looked
# up in its own list (emblems.json); a name not in the list gets no badge. Our source tags are its
# names, except these two.
my %BADGE = (deezerpodcast => 'deezer', sounds => 'bbc');

# The row's extid, or undef for the library and the web. An old station row (source 'radio') is
# badged from its url scheme.
# An album row with the service's own album id carries the real "<svc>:album:<id>"; any other
# row carries the bare "<svc>:" — on a SlimBrowse row the prefix is all Material reads.
sub extid {
    my ($e) = @_;
    my $pfx = $e->{source} // '';
    $pfx = ($e->{url} // '') =~ m{^(\w+):} ? lc $1 : '' if $pfx eq 'radio';
    return undef if $pfx =~ /^(?:library|https?|)$/;
    $pfx = $BADGE{$pfx} || $pfx;
    my $id = ref $e->{ref} eq 'HASH' ? $e->{ref}{svc_album_id} : undef;
    return ($e->{kind} // '') eq 'album' && defined $id && length $id ? "$pfx:album:$id" : "$pfx:";
}

sub isServiceSource { return $SERVICE{ $_[0] // '' } ? 1 : 0 }

# 'library' for a local file, the service tag for a known streaming scheme, otherwise the
# scheme itself (http, https, sounds, …).
sub sourceFromUrl {
    my ($url) = @_;
    return 'library' unless defined $url && $url =~ m{^(\w+)://};
    my $scheme = lc $1;
    return $scheme eq 'file' ? 'library' : $scheme;
}

# Where a track comes from: its source, and 1 when it is streamed.
sub trackSource {
    my ($track, $url) = @_;
    return $track->remote ? (sourceFromUrl($url), 1) : ('library', 0);
}

# The protocol handler's metadata for a url, always a hashref. Streaming services keep
# album, artist and cover here rather than on the LMS track row. (LL Sources::playingMeta)
sub playingMeta {
    my ($client, $url) = @_;
    return {} unless defined $url && length $url;
    my $handler = eval { Slim::Player::ProtocolHandlers->handlerForURL($url) } or return {};
    return {} unless $handler->can('getMetadataFor');
    my $meta = eval { $handler->getMetadataFor($client, $url) };
    return ref $meta eq 'HASH' ? $meta : {};
}

# A handler value can arrive as a plain string, a hash ({name => …}) or an object with a
# name. (HQPlayer Bridge Player::_handlerMeta)
sub _str {
    my ($v) = @_;
    return undef unless defined $v;
    if (ref $v) {
        $v = ref $v eq 'HASH' ? ($v->{name} // $v->{title})
           : eval { $v->can('name') } ? $v->name
           : undef;
    }
    return undef unless defined $v && !ref $v;
    $v =~ s/^\s+|\s+$//g;
    return length $v ? $v : undef;
}

sub _first { for (@_) { my $s = _str($_); return $s if defined $s } return undef }

# A Radio Paradise block that RP's own plugin treats as an announcement (see describe).
sub _rpAnnouncement {
    my ($song, $d) = @_;
    return 1 if (eval { $song->streamUrl } // '') =~ m{/dj/};
    return 1 if ($d->{title}  // '') =~ /listener-?supported/i;
    return 1 if ($d->{artist} // '') =~ /commercial-?free/i;
    return 0;
}

# Does this url play song after song on ONE url? LMS's own test: the handler's isRepeatingStream
# (Radio Paradise). There the url does not identify a song, the title does.
sub sharesUrl {
    my ($url, $song) = @_;
    my $handler = eval { Slim::Player::ProtocolHandlers->handlerForURL($url) } or return 0;
    return 0 unless $handler->can('isRepeatingStream');
    return eval { $handler->isRepeatingStream($song) } ? 1 : 0;
}

# The playing track's length in seconds, 0 if unknown. For a REMOTE track the protocol handler's
# figure comes first: it describes the song playing now, where the song's own can be missing (a
# queued streaming track the service has not described yet) or stale (Radio Paradise plays every
# song as a clone on one url; the clone keeps no length of its own and reads the shared track's,
# which RP's getMetadataFor only updates when asked, so at newsong it is the PREVIOUS song's).
# $meta, the handler's metadata, when the caller already has it.
sub trackDuration {
    my ($client, $song, $url, $remote, $meta) = @_;
    if ($remote) {
        my $m = ($meta || playingMeta($client, $url))->{duration};
        return $m + 0 if defined $m && !ref $m && $m =~ /^[\d.]+$/ && $m > 0;
    }
    return eval { $song->duration } || 0;
}

# The artist a group of tracks is keyed on. Services credit every artist on a track
# ("Kygo, Khalid, Gryffin" from Spotty), so two tracks of one album can carry different
# full credits; their FIRST credit agrees.
sub primaryArtist {
    my ($artist) = @_;
    return '' unless defined $artist;
    my ($p) = split /\s*(?:,|;|&|\bfeat\.?|\bft\.?|\bfeaturing\b|\bwith\b|\bx\b)\s*/i, $artist;
    $p //= '';
    $p =~ s/^\s+|\s+$//g;
    return lc $p;
}

# What identifies "the same album" for grouping back-to-back tracks: the library album id,
# a service album id, or failing both the service plus album title plus primary artist.
# undef means this track never groups (it has no album at all).
sub albumKey {
    my ($d) = @_;
    my $ref = $d->{ref} || {};
    return "lib:$ref->{album_id}" if $d->{source} eq 'library' && $ref->{album_id};
    return "$d->{source}:id:$ref->{svc_album_id}" if $ref->{svc_album_id};
    return undef unless defined $d->{album} && length $d->{album};
    return join ':', $d->{source}, 'name', lc($d->{album}) . '|' . primaryArtist($d->{artist});
}

# Is this remote url one we cannot identify a track in — a live stream? Service schemes are
# never radio (a service track with no duration is an error answer, not a station); any
# other remote url with no duration is. UNVERIFIED LIVE against every radio source.
sub isStation {
    my ($source, $duration, $remote) = @_;
    return 0 unless $remote;
    return 0 if isServiceSource($source) || $source eq 'deezerpodcast';
    return ($duration // 0) > 0 ? 0 : 1;
}

# Describe the playing song. Returns a hash, or undef with a reason for the log when the
# track is not something we record.
#
#   source, url, title, artist, album, year, artwork, duration,
#   is_station, album_key, ref (album_id + album_mbid, track_mbid, album_url for
#   libraryAlbum | svc_album_id, svc, release_type)
sub describe {
    my ($client, $song, $track, $url) = @_;
    return (undef, 'no url') unless defined $url && length $url;

    my ($source, $remote) = trackSource($track, $url);

    my %d = (source => $source, url => $url, ref => {});

    if (!$remote) {
        my $alb = eval { $track->album };
        $alb = undef unless ref $alb;
        $d{title}  = _str(eval { $track->title });
        $d{artist} = _str(eval { $track->artistName });
        if ($alb) {
            %d = (%d, _albumFacts($alb));
            if (my $aid = eval { $alb->id }) {
                $d{ref}{album_id} = $aid;
                # The keys that outlive the row id (libraryAlbum): a rescan renumbers the album.
                %{ $d{ref} } = (%{ $d{ref} }, _albumKeys($alb, $track));
            }
        }
        $d{artist} //= $d{album_artist};
        $d{duration} = trackDuration($client, $song, $url, 0);
    }
    else {
        my $meta = playingMeta($client, $url);
        # The handler's own title first: LMS stores the name of the row a track was started from
        # as its title (`playlist play <url> <title>`), and a favourite or one of our own track
        # rows is named "Title by Artist from Album". NOT for a plain web track: LMS's own HTTP
        # handler builds its title from that same row name, split at one " - " into artist and
        # title, so there the track's own title stays first. A station is named from $track below.
        my $web = $source =~ /^https?$/;
        $d{title}  = $web ? _first(eval { $track->title }, $meta->{title})
                          : _first($meta->{title}, eval { $track->title });
        # The same split gives the front half as the ARTIST. Recognised by the halves rejoining to
        # the track's own title; an artist the handler really has (stream metadata) is kept.
        my $split = $web && _isSplit($meta, eval { $track->title });
        $d{artist} = _first($split ? () : $meta->{artist}, eval { $track->artistName });
        $d{album}  = _first($meta->{album}, eval { $track->albumname });
        my $y = $meta->{year};
        $d{year}    = $y if defined $y && !ref $y && $y =~ /^\d{4}$/;
        $d{artwork} = _first(@{$meta}{qw(cover image icon artwork_url)});
        $d{duration} = trackDuration($client, $song, $url, 1, $meta);

        # Radio Paradise's station breaks ("Listener-supported" by "Commercial-free") and DJ talk
        # are blocks like any song, with a length. Not music: skipped by the RP plugin's OWN rule
        # (API.pm, the announcements it checks before playing): a /dj/ block url (it sets the block
        # url as the song's streamUrl), or that title or artist. Simon, 2026-09-24.
        return (undef, 'a Radio Paradise announcement') if $source eq 'radioparadise' && _rpAnnouncement($song, \%d);

        $d{is_station} = isStation($source, $d{duration}, 1);

        if ($d{is_station}) {
            # A station is named after the STATION, which is what the track title holds for a
            # stream (the menu title); the handler's title is the now-playing song. Stations are
            # not recorded since 1.0.15: the name is for Tracker's log line and old station rows.
            $d{title}  = _first(eval { $track->title }, $meta->{title}, $url);
            $d{artist} = undef;
            $d{album}  = undef;
            $d{source} = 'radio';
        }
        elsif ($d{duration} <= 0) {
            # A service track that reports no length: Spotty's "not authorised" / "no SSL"
            # answers put an error hint in title AND artist with duration 0. Never record it.
            return (undef, "no duration from $source");
        }
        else {
            my $aid = _first($meta->{albumId}, $meta->{album_id});
            $aid //= _spotifyAlbumId($url) if $source eq 'spotify';
            if (defined $aid) {
                $d{ref}{svc_album_id} = $aid;
                $d{ref}{svc}          = $source;
                # Already asked this run (fetchReleaseType): an album promotion rewrites the
                # entry's ref from THIS hash, so it must carry the type too.
                my $rt = $source eq 'qobuz' ? $QOBUZ_TYPE{$aid} : undef;
                $d{ref}{release_type} = $rt if $rt;
            }
        }
    }

    return (undef, 'no title') unless defined $d{title} && length $d{title};
    $d{album_key} = $d{is_station} ? "station:$url" : albumKey(\%d);
    return \%d;
}

# Did LMS's HTTP handler make its artist and title by splitting this title at " - "?
sub _isSplit {
    my ($meta, $title) = @_;
    my ($a, $t) = (_str($meta->{artist}), _str($meta->{title}));
    $title = _str($title);
    return 0 unless defined $a && defined $t && defined $title;
    my $sq = sub { (my $v = lc shift) =~ s/\s+/ /g; $v };
    return $sq->("$a - $t") eq $sq->($title) ? 1 : 0;
}

# The Spotify release id of a playing track, from Spotty's own track cache (no Web API
# call). Spotty's getMetadataFor publishes no album id. (LL Played::_spotifyAlbumRecord)
sub _spotifyAlbumId {
    my ($url) = @_;
    (my $uri = $url) =~ s{/}{}g;
    return undef unless $uri =~ /^spotify:track:/;
    return undef unless Plugins::Spotty::API->can('trackCached');
    my $cached = eval { Plugins::Spotty::API->trackCached(undef, $uri, { noLookup => 1 }) };
    $log->warn("Listening History: Spotty trackCached died for $uri: $@") if $@;
    return undef unless ref $cached eq 'HASH' && ref $cached->{album} eq 'HASH';
    my $id = $cached->{album}{id};
    return (defined $id && length $id) ? $id : undef;
}

# ---------------------------------------------------------------------------
# Replay
# ---------------------------------------------------------------------------

# The service's call for this album's tracks, and what to pass it. Nothing when its plugin is not
# installed, or the album has no id. (LL Sources::_streamingAlbumNode)
sub _albumNode {
    my ($source, $albumId) = @_;
    return unless defined $albumId && length $albumId;
    my ($plugin, $call, $args) = @{ $SERVICE{$source} || [] } or return;
    my $code = $plugin->can($call) or return;
    return ($code, $args->($albumId));
}

# A service's page for the artist of a track, by the track's id. TIDAL's answer is a list of one, the
# artist, who has no name when the lookup failed.
my %ARTIST_PAGE = (
    qobuz => sub {
        my ($client, $cb, $id) = @_;
        Plugins::Qobuz::Plugin::getAPIHandler($client)->getTrackInfo(sub {
            my $artist = $_[0]{artistId} or return $cb->();
            Plugins::Qobuz::Plugin::QobuzArtist($client, $cb, {}, { artistId => $artist });
        }, $id);
    },
    tidal => sub {
        my ($client, $cb, $id) = @_;
        Plugins::TIDAL::Plugin::getAPIHandler($client)->track(sub {
            my $artist = $_[0]{artist}{id} or return $cb->();
            Plugins::TIDAL::Plugin::getArtist($client, sub { my $page = $_[0]{items}[0]; $cb->($page->{name} && $page) }, {}, { artistId => $artist });
        }, $id);
    },
);

# Which pages a track's service has for it: 'album', 'artist', both or none.
sub servicePages {
    my ($e) = @_;
    return unless $e->{kind} eq 'track' && _albumNode($e->{source}, $e->{ref}{svc_album_id});
    return grep { defined $e->{$_} && ($_ eq 'album' || $ARTIST_PAGE{ $e->{source} }) } qw(album artist);
}

# The rows of a track's artist page; none when the service has no answer.
sub artistPage {
    my ($client, $e, $cb) = @_;
    my ($id) = $e->{url} =~ m{^\w+://(\d+)};
    eval { $ARTIST_PAGE{ $e->{source} }->($client, sub { $cb->($_[0] && $_[0]{items} || []) }, $id); 1 } or do {
        $log->warn("Listening History: $e->{source} artist page died: $@");
        $cb->([]);
    };
}

# The tracks that were actually played for an entry, as playable items. Always available,
# for any source, which is why it is the fallback for every album the service cannot rebuild.
sub playedTracks {
    my ($entry) = @_;
    my $plays = Plugins::ListeningHistory::DB->can('plays')->($entry->{id});
    my %seen;
    return [ map {
        { name => $_->{title} // $_->{url}, type => 'audio', url => $_->{url},
          ($entry->{artwork} ? (image => $entry->{artwork}) : ()) }
    } grep { defined $_->{url} && !$seen{ $_->{url} }++ } @$plays ];
}

sub _libraryTracks {
    my ($albumId) = @_;
    my @items;
    my $rs = eval {
        Slim::Schema->search('Track', { 'album.id' => $albumId },
            { join => 'album', order_by => 'me.disc, me.tracknum' });
    } or return [];
    while (my $t = $rs->next) {
        push @items, { name => $t->title, type => 'audio', url => $t->url };
    }
    return \@items;
}

# Those of these library albums that LMS has now, by id: its own albums query, asked once for a whole
# list. Each has disccount, release_type and compilation, where LMS knows them.
sub libraryAlbums {
    my @ids = grep { defined && /^\d+$/ } @_;
    return {} unless @ids;
    # 500 at a time: some of LMS's SQLite builds take no more than 999 in one query.
    return { %{ libraryAlbums(splice @ids, 0, 500) }, %{ libraryAlbums(@ids) } } if @ids > 500;
    my $req = Slim::Control::Request::executeRequest(undef,
        ['albums', 0, scalar @ids, 'album_id:' . join(',', @ids), 'tags:qwW']);
    return { map { $_->{id} => $_ } @{ $req->getResult('albums_loop') || [] } };
}

# ---------------------------------------------------------------------------
# A library entry's album, found again after a rescan. `ref.album_id` is LMS's albums.id, a row
# number: "Clear library and rescan" (schema_clear.sql DELETEs the table; the id is AUTOINCREMENT,
# so an old number is never reused) and a retag of the album's title or artist both leave it
# pointing at NOTHING, never at another album. So the album is looked for the way LMS itself
# keeps things across a rescan, most exact key first (Simon, 2026-09-24: "follow what LMS does"):
#
#   1. the row id, while it still exists
#   2. the album's MusicBrainz release id (albums.musicbrainz_id) — how the scanner itself tells
#      one tagged album from another (_createOrUpdateAlbum)
#   3. the files that were played — persist.db's urlmd5; a wipe and a retag keep the path
#   4. the track's MusicBrainz id — persist.db's FIRST key, but here only when it names ONE album:
#      it is the RECORDING id (MUSICBRAINZ_TRACKID / UFID), which repeats on every compilation
#      the song is on. After the urls for that reason: a url that resolves is exact.
#   5. LMS's own album url, `Album::url` (extid, else db:album.title=…&contributor.name=…), which
#      is how an LMS favourite finds its album again — by name, the first match. Only once every
#      exact key has failed: it is what recovers an untagged album whose files were moved.
#
# A find by 2–5 is written back (relinkLibrary), so the next read is step 1 again. Never while a
# scan runs: the library is half-built (persist.db skips its writes then too, LMS bug 16003).
# ---------------------------------------------------------------------------

my $UUID = qr/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

sub _mbid {
    my ($v) = @_;
    return (defined $v && !ref $v && $v =~ $UUID) ? $v : undef;
}

# What an entry shows of a library album, from LMS's own record of it; only what LMS has.
sub _albumFacts {
    my ($alb) = @_;
    my $year = eval { $alb->year };
    my $art  = eval { $alb->artwork };
    my %f = (
        album        => _str(eval { $alb->title }),
        album_artist => _str(eval { $alb->contributor ? $alb->contributor->name : undef }),
        year         => $year && $year =~ /^\d{4}$/ ? $year : undef,
        artwork      => $art && $art !~ /^-/ ? "/music/$art/cover" : undef,
    );
    return map { defined $f{$_} ? ($_ => $f{$_}) : () } keys %f;
}

# The lasting keys of a library album, and of the track played from it when there is one.
sub _albumKeys {
    my ($alb, $track) = @_;
    my %k;
    my $url = eval { $alb->url };
    $k{album_url}  = $url if defined $url && !ref $url && length $url;
    my $am = _mbid(eval { $alb->musicbrainz_id });
    $k{album_mbid} = $am if $am;
    my $tm = $track ? _mbid(eval { $track->musicbrainz_id }) : undef;
    $k{track_mbid} = $tm if $tm;
    return %k;
}

sub _scanning { return eval { Slim::Music::Import->stillScanning } ? 1 : 0 }

# The urls an entry played: a track entry's own, an album entry's plays.
sub _entryUrls {
    my ($e) = @_;
    my %seen;
    my @urls = grep { defined && length && !$seen{$_}++ }
        ($e->{url}, map { $_->{url} } @{ Plugins::ListeningHistory::DB->can('plays')->($e->{id}) || [] });
    return @urls;
}

sub _trackForUrl {
    my ($url) = @_;
    my $t = eval { Slim::Schema->objectForUrl({ url => $url, create => 0 }) };
    return (ref $t && eval { $t->can('album') }) ? $t : undef;
}

# The one album every item maps to, or undef when they disagree or none maps.
sub _sameAlbum {
    my %by;
    for my $alb (@_) {
        my $id = ref $alb ? eval { $alb->id } : undef;
        $by{$id} //= $alb if defined $id;
    }
    return keys %by == 1 ? (values %by)[0] : undef;
}

sub _byAlbumMbid {
    my ($ref, $urls) = @_;
    my $mbid = _mbid($ref->{album_mbid}) or return undef;
    my @albums = eval { Slim::Schema->search('Album', { musicbrainz_id => $mbid })->all };
    return $albums[0] if @albums == 1;
    return undef unless @albums;
    # One release split into several albums (a disc per album): the one this entry played.
    my %ours = map { my $al = eval { $_->album }; $al ? (eval { $al->id } => 1) : () }
               grep { defined } map { _trackForUrl($_) } @$urls;
    my @hit = grep { $ours{ eval { $_->id } // '' } } @albums;
    return @hit == 1 ? $hit[0] : undef;
}

sub _byUrls {
    my ($urls) = @_;
    return _sameAlbum(map { my $t = _trackForUrl($_); $t ? eval { $t->album } : () } @$urls);
}

sub _byTrackMbid {
    my ($ref) = @_;
    my $mbid = _mbid($ref->{track_mbid}) or return undef;
    my @tracks = eval { Slim::Schema->search('Track', { musicbrainz_id => $mbid })->all };
    return _sameAlbum(map { eval { $_->album } || () } @tracks);
}

sub _byAlbumUrl {
    my ($e) = @_;
    my $ref = $e->{ref} || {};
    my $url = $ref->{album_url};
    # Stored before the keys were: an ALBUM entry's artist is the album artist (the promotion
    # stores album_artist), so LMS's url can be rebuilt; a track entry's artist is the track's.
    # Built from the stored names, which describe() trimmed (_str): an album whose title starts or
    # ends in whitespace is not found this way.
    if (!defined $url && ($e->{kind} // '') eq 'album'
        && defined $e->{album} && length $e->{album} && defined $e->{artist} && length $e->{artist})
    {
        require URI::Escape;
        $url = sprintf('db:album.title=%s&contributor.name=%s',
            URI::Escape::uri_escape_utf8($e->{album}), URI::Escape::uri_escape_utf8($e->{artist}));
    }
    return undef unless defined $url && $url =~ /^db:album\./;
    my $alb = eval { Slim::Schema->objectForUrl({ url => $url, create => 0 }) };
    return (ref $alb && eval { $alb->id }) ? $alb : undef;
}

# The names an entry should carry for $alb, where they differ from what it carries now (Simon,
# 2026-09-24: history follows the library — a retag renames the row, so it groups and searches
# with the plays that come after it). An ALBUM entry: title, album artist (the name the promotion
# stores) and year. A TRACK entry: album and year, and its own track's title and artist when its
# file is still on this album. Trimmed as describe() trims (_str), so a name never differs by
# whitespace alone. The play log (plays) keeps what was heard.
sub _nameChanges {
    my ($e, $alb) = @_;
    my %n;
    my $set = sub { my ($k, $v) = @_; $n{$k} = $v if defined $v && ($e->{$k} // '') ne $v };
    my %f = _albumFacts($alb);
    $set->($_ => $f{$_}) for qw(album year);
    if (($e->{kind} // '') eq 'album') {
        $set->(artist => $f{album_artist});
    }
    elsif (my $t = _trackForUrl($e->{url})) {
        my $ta = eval { $t->album };
        if ($ta && (eval { $ta->id } // '') eq (eval { $alb->id } // '-')) {
            $set->(title  => _str(eval { $t->title }));
            $set->(artist => _first(eval { $t->artistName }, $f{album_artist}));
        }
    }
    return %n;
}

# The live LMS album of a library entry, or undef (in list context also what was written:
# 'relinked', 'renamed' or ''). A stale album is found again, lasting keys an older entry lacks are
# stored, and its names follow the library's. For an entry being opened (resolveTracks) and the
# pass after a rescan (sweepTick), never for a list.
sub libraryAlbum {
    my ($e) = @_;
    my $out = sub { return wantarray ? @_ : $_[0] };
    return $out->(undef, '') unless ref $e eq 'HASH' && ($e->{source} // '') eq 'library';
    my $ref = ref $e->{ref} eq 'HASH' ? $e->{ref} : {};
    my $old = $ref->{album_id} or return $out->(undef, '');

    if (my $alb = eval { Slim::Schema->find('Album', $old) }) {
        return $out->($alb, '') if _scanning();
        my %w;
        if (!defined $ref->{album_url}) {
            my $t;
            for (_entryUrls($e)) { last if $t = _trackForUrl($_) }
            %w = _albumKeys($alb, $t);
        }
        my %n = _nameChanges($e, $alb);
        return $out->($alb, '') unless %w || %n;
        return $out->($alb, '') unless Plugins::ListeningHistory::DB::relinkLibrary($e->{id}, $old, { album_id => $old, %w, %n });
        %$ref = (%$ref, %w);
        @{$e}{ keys %n } = values %n;
        return $out->($alb, %n ? 'renamed' : '');
    }

    my @urls = _entryUrls($e);
    my ($alb, $how);
    ($alb = _byAlbumMbid($ref, \@urls)) and $how = 'album MusicBrainz id';
    $alb or (($alb = _byUrls(\@urls))   and $how = 'played files');
    $alb or (($alb = _byTrackMbid($ref)) and $how = 'track MusicBrainz id');
    $alb or (($alb = _byAlbumUrl($e))   and $how = 'album name');
    return $out->(undef, '') unless $alb;

    my $new = eval { $alb->id } or return $out->(undef, '');
    my %f = _albumFacts($alb);
    my %n = _nameChanges($e, $alb);
    my %new = (album_id => $new, _albumKeys($alb, undef), %n,
               (_mbid($ref->{track_mbid}) ? (track_mbid => $ref->{track_mbid}) : ()),
               ($f{artwork} ? (artwork => $f{artwork}) : ()));
    if (_scanning()) {
        $log->info("Listening History: entry $e->{id} album $old is now $new (by $how); not stored during a scan");
        return $out->($alb, '');
    }
    return $out->($alb, '') unless Plugins::ListeningHistory::DB::relinkLibrary($e->{id}, $old, \%new);
    $log->info("Listening History: entry $e->{id} album $old is now $new (found by $how)");
    $e->{artwork}   = delete $new{artwork} if defined $new{artwork};
    $e->{album_key} = "lib:$new" if ($e->{album_key} // '') eq "lib:$old";
    @{$e}{ keys %n } = values %n;
    delete @new{ keys %n };
    %$ref = (%$ref, %new);
    $e->{ref} = $ref;
    return $out->($alb, 'relinked');
}

# ---------------------------------------------------------------------------
# The sweep after a rescan. A rescan is when albums are renumbered and renamed, so when LMS says
# one has finished (['rescan', 'done'], Slim::Music::Import) every library entry is run through
# libraryAlbum: a stale album is found again, the names follow the library, and an entry
# recorded before the lasting keys gains them. Also once after startup, for a scan that finished
# while the plugin was not running. SWEEP_BATCH entries per tick, SWEEP_GAP seconds apart, so the
# server never stalls; while a scan runs it waits and carries on from where it was.
# ---------------------------------------------------------------------------
use constant SWEEP_BATCH => 25;
use constant SWEEP_GAP   => 1;
use constant SWEEP_WAIT  => 30;

my %SWEEP;   # { after => last entry id done, seen, relinked, renamed } while a sweep is under way;
             # a relink that also renamed counts once, as relinked

sub startSweep {
    my ($delay) = @_;
    Slim::Utils::Timers::killTimers(undef, \&sweepTick);
    %SWEEP = (after => 0, seen => 0, relinked => 0, renamed => 0);
    Slim::Utils::Timers::setTimer(undef, time() + ($delay // 10), \&sweepTick);
    return;
}

sub stopSweep {
    Slim::Utils::Timers::killTimers(undef, \&sweepTick);
    %SWEEP = ();
    return;
}

# Timer body. A named sub, so killTimers can pair on the coderef.
sub sweepTick {
    return unless %SWEEP;
    if (_scanning()) {
        Slim::Utils::Timers::setTimer(undef, time() + SWEEP_WAIT, \&sweepTick);
        return;
    }
    my $rows = Plugins::ListeningHistory::DB::libraryAfter($SWEEP{after}, SWEEP_BATCH);
    unless (@$rows) {
        my $msg = "Listening History: library check done — $SWEEP{seen} entries, $SWEEP{relinked} "
                . "found their album again, $SWEEP{renamed} renamed to follow the library";
        ($SWEEP{relinked} || $SWEEP{renamed}) ? $log->warn($msg) : $log->info($msg);
        %SWEEP = ();
        return;
    }
    for my $e (@$rows) {
        $SWEEP{after} = $e->{id};
        $SWEEP{seen}++;
        my (undef, $what) = eval { libraryAlbum($e) };
        $log->error("Listening History: checking entry $e->{id} failed: $@") if $@;
        $SWEEP{relinked}++ if ($what // '') eq 'relinked';
        $SWEEP{renamed}++  if ($what // '') eq 'renamed';
    }
    Slim::Utils::Timers::setTimer(undef, time() + SWEEP_GAP, \&sweepTick);
    return;
}

# A stored ALBUM entry as playable tracks: the whole album when its library or service can
# rebuild it, otherwise the tracks that were played. $cb->(\@items).
sub resolveTracks {
    my ($client, $entry, $cb) = @_;
    my $ref = $entry->{ref} || {};

    if ($entry->{source} eq 'library' && $ref->{album_id}) {
        my $alb   = libraryAlbum($entry);
        my $items = $alb ? _libraryTracks(eval { $alb->id }) : [];
        return $cb->(@$items ? $items : playedTracks($entry));
    }

    my ($code, $pt) = _albumNode($ref->{svc} // $entry->{source}, $ref->{svc_album_id});
    return $cb->(playedTracks($entry)) unless $code;

    my $done;
    my $answer = sub {
        return if $done++;
        my $res = shift;
        # Qobuz, TIDAL and Deezer answer { items => [...] }; others a bare arrayref.
        my $items = ref $res eq 'HASH'  ? ($res->{items} || [])
                  : ref $res eq 'ARRAY' ? $res : [];
        # Only what LMS can play: Qobuz sends info rows too ('Credits', 'Copyright', …).
        my @tracks = grep { Slim::Control::XMLBrowser::hasAudio($_) } @$items;
        unless (@tracks) {
            $log->warn("Listening History: $entry->{source} returned no tracks for album "
                . "$ref->{svc_album_id} — playing the tracks that were recorded");
            return $cb->(playedTracks($entry));
        }
        $cb->(\@tracks);
    };
    eval { $code->($client, $answer, {}, $pt); 1 } or do {
        $log->warn("Listening History: $entry->{source} album call died: $@");
        $answer->([]);
    };
    return;
}

# ---------------------------------------------------------------------------
# Release type — ALBUM, EP, SINGLE, COMPILATION …, the types LMS groups an artist's releases by
# (Simon, 2026-09-19: "By release … break them down like LMS"). Upper-case, as LMS stores them.
# ---------------------------------------------------------------------------

# The type of an entry's release. A LIBRARY album's is what LMS says now ($albums: libraryAlbums),
# with Material's rule (browse-resp.js) that a compilation with no type, or ALBUM, is a COMPILATION.
# QOBUZ's is what fetchReleaseType stored when it played. No other service states one, so the rest
# are ALBUM, as Material assumes; so is a library album LMS no longer has under that id (a list does
# not search for it: the sweep after a rescan does, or opening the entry).
sub releaseType {
    my ($e, $albums) = @_;
    my $alb = $e->{source} eq 'library' ? $albums->{ $e->{ref}{album_id} // '' } : undef;
    my $type = _normType($alb ? $alb->{release_type} : undef) || _normType($e->{ref}{release_type}) || 'ALBUM';
    return $alb && $alb->{compilation} && $type eq 'ALBUM' ? 'COMPILATION' : $type;
}

# A service's own spelling of an LMS type. Qobuz's album object says `epmini` for an EP (its
# `album` / `single` already match), and its plugin shows that raw as "Epmini". Applied on every
# read as well as on store, so an entry stored before the alias existed is read right too.
my %TYPE_ALIAS = (EPMINI => 'EP');

sub _normType {
    my ($t) = @_;
    return undef unless defined $t && !ref $t;
    $t = uc $t;
    $t =~ s/^\s+|\s+$//g;
    return undef unless length $t;
    return $TYPE_ALIAS{$t} // $t;
}

# The order Material lists release types in (browse-resp.js RELEASE_TYPES); any other type
# follows, A–Z.
my @TYPE_ORDER = qw(ALBUM EP BOXSET BESTOF COMPILATION SINGLE APPEARANCE);
my %TYPE_RANK  = map { $TYPE_ORDER[$_] => $_ } 0 .. $#TYPE_ORDER;

sub sortReleaseTypes {
    return sort { ($TYPE_RANK{$a} // @TYPE_ORDER) <=> ($TYPE_RANK{$b} // @TYPE_ORDER) || $a cmp $b } @_;
}

# LMS's own plural name for a type: "Albums", "EPs", "Singles". A type it has no name for comes
# back as it was sent, so it is sent spelled out.
sub releaseTypeLabel {
    my ($client, $type) = @_;
    return Slim::Schema::Album->releaseTypeName(join(' ', map { ucfirst lc } split /\s+/, $type), $client);
}

# Ask Qobuz for a release's type: its album object states album / ep / single (LL
# Sources::classifyRelType uses the same call). Once per album per server run; $cb gets the
# upper-cased type, or undef. Every other source answers undef at once.
sub fetchReleaseType {
    my ($client, $source, $aid, $cb) = @_;
    return $cb->(undef) unless ($source // '') eq 'qobuz' && defined $aid && length $aid;
    return $cb->($QOBUZ_TYPE{$aid}) if $QOBUZ_TYPE{$aid};
    my $api = Plugins::Qobuz::Plugin->can('getAPIHandler')
        ? eval { Plugins::Qobuz::Plugin::getAPIHandler($client) } : undef;
    return $cb->(undef) unless $api && $api->can('getAlbum');
    my $done;
    my $ok = eval {
        $api->getAlbum(sub {
            return if $done++;
            my $album = shift;
            my $rt = _normType(ref $album eq 'HASH' ? $album->{release_type} : undef);
            $QOBUZ_TYPE{$aid} = $rt if $rt;
            $cb->($rt);
        }, $aid);
        1;
    };
    return if $ok;
    $log->warn("Listening History: Qobuz getAlbum died: $@");
    $cb->(undef) unless $done++;
}

1;
