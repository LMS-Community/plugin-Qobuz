package Plugins::Qobuz::ProtocolHandler;

# Handler for qobuz:// URLs

use strict;
use base qw(Slim::Player::Protocols::HTTPS);
use Scalar::Util qw(blessed);
use Text::Unidecode;

use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

use Plugins::Qobuz::API;
use Plugins::Qobuz::API::Common;
use Plugins::Qobuz::Reporting;

use constant MP3_BITRATE => 320_000;
use constant CAN_FLAC_SEEK => (Slim::Utils::Versions->compareVersions($::VERSION, '8.0.0') >= 0 && UNIVERSAL::can('Slim::Utils::Scanner::Remote', 'parseFlacHeader'));

use constant PAGE_URL_REGEXP => qr{(?:open|play)\.qobuz\.com/(.+)/([a-z0-9]+)};
Slim::Player::ProtocolHandlers->registerURLHandler(PAGE_URL_REGEXP, __PACKAGE__) if Slim::Player::ProtocolHandlers->can('registerURLHandler');

my $cache = Plugins::Qobuz::API::Common->getCache();
my $log   = logger('plugin.qobuz');
my $prefs = preferences('plugin.qobuz');

sub new {
	my $class  = shift;
	my $args   = shift;

	my $client    = $args->{client};
	my $song      = $args->{song};
	my $streamUrl = $song->streamUrl() || return;

	main::DEBUGLOG && $log->is_debug && $log->debug( 'Remote streaming Qobuz track: ' . $streamUrl );

	my $mime = $song->pluginData('mime');

	my $sock = $class->SUPER::new( {
		url     => $streamUrl,
		song    => $song,
		client  => $client,
#		bitrate => $mime =~ /flac/i ? 750_000 : MP3_BITRATE,
	} ) || return;

	${*$sock}{contentType} = $mime;

	return $sock;
}

sub canSeek { 1 }

sub getSeekDataByPosition {
	my $class = shift;
	$class->SUPER::getSeekDataByPosition(@_) if CAN_FLAC_SEEK;
}

sub getSeekData {
	my $class = shift;
	my ( $client, $song, $newtime ) = @_;

	my $url = $song->currentTrack()->url() || return;

	my ($id, $type) = $class->crackUrl($url);

	if ($type eq 'mp3' && !$song->bitrate()) {
		$song->bitrate(MP3_BITRATE);
	}

	return $class->SUPER::getSeekData(@_) if CAN_FLAC_SEEK;

	my $bitrate = $song->bitrate();

	return unless $bitrate;

	return {
		sourceStreamOffset => ( $bitrate * $newtime ) / 8,
		timeOffset         => $newtime,
	};
}

sub scanUrl {
	my ($class, $url, $args) = @_;
	$args->{cb}->( $args->{song}->currentTrack() );
}

sub getFormatForURL {
	my ($class, $url) = @_;

	my ($id, $type) = $class->crackUrl($url);

	if ($type =~ /^(flac|mp3)$/) {
		$type =~ s/flac/flc/;
		return $type;
	}

	my $info = Plugins::Qobuz::API->getCachedFileInfo($id || $url);

	return $info->{mime_type} =~ /flac/ ? 'flc' : 'mp3' if $info && $info->{mime_type};

	# fall back to whatever the user can play
	return Plugins::Qobuz::API::Common->getStreamingFormat();
}

sub getFavoriteType {
	my ($class, $url) = @_;

	my ($type) = $url =~ PAGE_URL_REGEXP;
	($type) = $url =~ /^qobuz:(\w+):(\w+)$/ if !$type;
	return $type eq 'album' ? 'playlist' : undef;
}

sub explodePlaylist {
	my ( $class, $client, $url, $cb, $browse ) = @_;

	my ($type, $id) = $url =~ PAGE_URL_REGEXP;
	($type, $id) = $url =~ /^qobuz:(\w+):(\w+)$/ if !($type && $id);

	if ($type && $id) {
		if ($type eq 'track') {
			$url = "qobuz://$id." . Plugins::Qobuz::API::Common->getStreamingFormat($url);
		}
		else {
			$url = "qobuz://$type:$id.qbz";
		}
	}

	if ( $url =~ m{^qobuz://(playlist|album)?:?([0-9a-z]+)\.qbz}i ) {
		my $type = $1;
		my $id = $2;

		my $getter = $type eq 'album' ? 'getAlbum' : 'getPlaylistTracks';

		if ( $getter eq 'getAlbum' && $browse ) {
			my $items = Plugins::Qobuz::Plugin::QobuzGetTracks(
				$client,
				sub {
					my $items = shift;
					$cb->($items);
				},
				{},
				{
					album_id => $id
				}
			);
		}
		else {
			Plugins::Qobuz::Plugin::getAPIHandler($client)->$getter(sub {
				my $response = shift || [];

				my $uris = [];

				if ($response && ref $response eq 'HASH' && $response->{tracks} && ref $response->{tracks} eq 'HASH') {
					$uris = {
						items => [
							map {
								Plugins::Qobuz::Plugin::_trackItem($client, $_);
							} @{$response->{tracks}->{items}}
						]
					};
				}

				$cb->($uris);
			}, $id);
		}
	}
	else {
		$cb->([$url])
	}
}

# Optionally override replaygain to use the supplied gain value
sub trackGain {
	my ( $class, $client, $url ) = @_;

	main::INFOLOG && $log->info("Url: $url");

 	my $rgmode = preferences('server')->client($client)->get('replayGainMode');

	if ( $rgmode == 0 ) {  # no replay gain
		return undef;
	}

	my $gain = 0;
	my $peak = 0;
	my $netGain = 0;
	my $album;

	my ($id) = $class->crackUrl($url);
	main::INFOLOG && $log->info("Id: $id");

	my $meta = $cache->get('trackInfo_' . $id);
	main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($meta));

	if (!$meta) {
		main::INFOLOG && $log->info("Get track info failed for url $url - id($id)");
	} else {
		my $rgType = "default";
		my $serverPrefs = preferences('server');

		if ($rgmode == 1   # track gain
			|| (  # ...OR not in the cached favorites
				!($album = $cache->get('album_with_tracks_' . $meta->{albumId}))
				&& (  # ...AND not in cached albums
					!($album = $cache->get('albumInfo_' . $meta->{albumId})))
				)
			|| !ref $album  # ...OR the track info was not populated from an album
			|| !defined $album->{replay_gain} ) {  #...OR album gain not specified
			if ($rgmode != 2) {  # default to 0 gain if using album gain, otherwise use the track gain
				$gain = $meta->{replay_gain} // $serverPrefs->client($client)->get('remoteReplayGain');
				$peak = $meta->{replay_peak} || 0;
				$rgType = "track";
			}
		} elsif ($rgmode == 2) {  # album gain
			$gain = $album->{replay_gain} || 0;
			$peak = $album->{replay_peak} || 0;
			$rgType = "album";
		} else {  # use smart gain
			my $prevMatch = Slim::Player::ReplayGain->trackAlbumMatch($client, -1);
			my $nextMatch = Slim::Player::ReplayGain->trackAlbumMatch($client, 1) if !$prevMatch;
			if ( ($prevMatch || $nextMatch) ) {  # smart gain says use album gain
				main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($album));
				$gain = $album->{replay_gain} || 0;
				$peak = $album->{replay_peak} || 0;
				$rgType = "album (smart)";
			} else {  # smart gain says track gain
				$gain = $meta->{replay_gain} // $serverPrefs->client($client)->get('remoteReplayGain');
				$peak = $meta->{replay_peak} || 0;
				$rgType = "track (smart)";
			}
			main::INFOLOG && $log->info("previous track match=$prevMatch : next track match=$nextMatch");
		}
		main::INFOLOG && $log->info("Using $rgType gain value of $gain : $peak for track: " . $meta->{title} );
	}

	$netGain = Slim::Player::ReplayGain::preventClipping($gain, $peak);
	main::INFOLOG && $log->info("Net replay gain: $netGain");
	return $netGain;
}

sub canDirectStreamSong {
	my ( $class, $client, $song ) = @_;

	return $class->SUPER::canDirectStreamSong($client, $song) if CAN_FLAC_SEEK;

	# We need to check with the base class (HTTP) to see if we
	# are synced or if the user has set mp3StreamingMethod
	return $class->SUPER::canDirectStream( $client, $song->streamUrl() );
}

# parseHeaders is used for proxied streaming
sub parseHeaders {
	my ( $self, @headers ) = @_;

	__PACKAGE__->parseDirectHeaders( $self->client, $self->url, @headers );

	return $self->SUPER::parseHeaders( @headers );
}

sub parseDirectHeaders {
	my $class   = shift;
	my $client  = shift || return;
	my $url     = shift;
	my @headers = @_;

	# May get a track object
	if ( blessed($url) ) {
		$url = $url->url;
	}

	my $bitrate     = 750_000;
	my $contentType = 'flc';

	my $length;

	foreach my $header (@headers) {
		if ( $header =~ /^Content-Length:\s*(.*)/i ) {
			$length = $1;
		}
		# allows seeking in flac files, see getSeekData()
		elsif ( $header =~ /^Content-Range:.*\/+(.*)/i ) {
			$length = $1;
		}
		elsif ( $header =~ /^Content-Type:.*(?:mp3|mpeg)/i ) {
			$bitrate = MP3_BITRATE;
			$contentType = 'mp3';
		}
	}

	my $song = $client->streamingSong();

	# try to calculate exact bitrate so we can display correct progress
	my $meta = $class->getMetadataFor($client, $url);
	my $duration = $meta->{duration};
	my $offset = $song->seekdata() ? $song->seekdata()->{'timeOffset'} : 0;

	# sometimes we only get a 30s/mp3 sample
	if ($meta->{streamable} && $meta->{streamable} eq 'sample' && $contentType eq 'mp3') {
		$duration = 30;
	}

	$song->duration($duration);

	if ($length && $contentType eq 'flc') {
		$bitrate = $length*8 / ($duration - $offset) if $duration > $offset;
		$song->bitrate($bitrate) if $bitrate;
	}

	if ($client) {
		$client->currentPlaylistUpdateTime( Time::HiRes::time() );
		Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
	}

	$song->track->setAttributes($meta);  # This change allows replay gain to be done by LMS

	Plugins::Qobuz::Reporting->startStreaming($client);

	# title, bitrate, metaint, redir, type, length, body
	return (undef, $bitrate, 0, undef, $contentType, $length, undef);
}

sub getMetadataFor {
	my ( $class, $client, $url ) = @_;

	my ($id) = $class->crackUrl($url);
	$id ||= $url;

	my $meta;

	# grab metadata from backend if needed, otherwise use cached values
	if ($id && $client && $client->master->pluginData('fetchingMeta')) {
		Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
		$meta = Plugins::Qobuz::API->getCachedFileInfo($id);
	}
	elsif ($id) {
		$client->master->pluginData( fetchingMeta => 1 ) if $client;

		$meta = Plugins::Qobuz::Plugin::getAPIHandler($client)->getTrackInfo(sub {
			$client->master->pluginData( fetchingMeta => 0 ) if $client;
		}, $id);
	}

	return unless defined wantarray;  # caller only wants to refresh the cache (if needed)

	$meta ||= {};
	if ($meta->{composer} =~ /^\s*various\s*composers\s*$/i) {
		delete $meta->{composer};
		delete $meta->{work};
	}
	if ($meta->{mime_type} && $meta->{mime_type} =~ /(fla?c|mp)/) {
		$meta->{type} = $meta->{mime_type} =~ /fla?c/ ? 'flc' : 'mp3';
	}
	$meta->{type} ||= $class->getFormatForURL($url);
	$meta->{ct} = $meta->{type};
	$meta->{bitrate} = $meta->{type} eq 'mp3' ? MP3_BITRATE : 750_000;

	if ($client && $client->playingSong && $client->playingSong->track->url eq $url) {
		$meta->{bitrate} = $client->playingSong->bitrate if $client->playingSong->bitrate;
		if ( my $track = $client->playingSong->currentTrack) {
			$meta->{samplerate} = $track->samplerate if $track->samplerate;
			$meta->{samplesize} = $track->samplesize if $track->samplesize;
		} else {
			$meta->{samplerate} = $client->playingSong->samplerate if $client->playingSong->samplerate;
			$meta->{samplesize} = $client->playingSong->samplesize if $client->playingSong->samplesize;
		}
	}

	$meta->{bitrate} = sprintf("%.0f" . Slim::Utils::Strings::string('KBPS'), $meta->{bitrate}/1000);

	if ($meta->{composer} && $prefs->get('showComposerWithArtist') && $meta->{artist} !~ /$meta->{composer}/) {
		$meta->{artist} .= ', ' . $meta->{composer};
	}

	if ($meta->{cover} && ref $meta->{cover}) {
		$meta->{cover} = Plugins::Qobuz::API::Common->getImageFromImagesHash($meta->{cover});
	}

	if ($meta->{version} && $prefs->get('appendVersionToTitle') && $meta->{version} ne $meta->{albumVersion}) {
		$meta->{title} .= " ($meta->{version})";
	}


	# user pref is for enhanced classical music display, and we have a classical release (this is where playlist track titles is set up)
	if ( isClassique($meta) ) {
		# if the title doesn't already contain the work text
		if ( $meta->{work} && index($meta->{title},$meta->{work}) == -1 ) {
			# remove composer name from track title
			if ( $meta->{composer} ) {
				# full name
				$meta->{title} =~ s/\Q$meta->{composer}\E:\s*//;
				# surname only
				my $composerSurname = (split " ", $meta->{composer})[-1];
				$meta->{title} =~ s/\Q$composerSurname\E:\s*//;
			}

			my $simpleWork = Slim::Utils::Text::ignoreCaseArticles(unidecode($meta->{work}), 1);
			$simpleWork =~ s/\W//g;
			my $simpleTitle = Slim::Utils::Text::ignoreCaseArticles(unidecode($meta->{title}), 1);
			$simpleTitle =~ s/\W//g;
			if ( $simpleWork ne $simpleTitle ) {
				$meta->{title} =  $meta->{work} . string('COLON') . ' ' . $meta->{title};
			}
		}

		# Prepend composer surname to title unless it's at the beginning of the work/title (code above only strips out composer+COLON
		# and tracks exist where the composer name in the body of the title - we should still prepend composer to these.
		if ( $meta->{composer} ) {
			my $composerSurname = (split " ", $meta->{composer})[-1];
			if ( !($meta->{title} =~ /^\Q$meta->{composer}\E/ || $meta->{title} =~ /^\Q$composerSurname\E/) ) {
				$meta->{title} =  $composerSurname . string('COLON') . ' ' . $meta->{title};
			}
		}
	}

	if ( $prefs->get('parentalWarning') && $meta->{parental_warning} ) {
		$meta->{title} .= ' [E]';
	}

	if ( $prefs->get('showDiscs') ) {
		$meta->{album} = Slim::Music::Info::addDiscNumberToAlbumTitle($meta->{album},$meta->{media_number},$meta->{media_count});
	}

	# When the user is not browsing via album, genre is a map, not a simple string. Check for this and correct it.
	if ( ref $meta->{genre} ne "" ) {
		$meta->{genre} = $meta->{genre}->{name};
	}

	$meta->{tracknum} = $meta->{track_number};
	return $meta;
}

sub getIcon {
	my ($class, $url) = @_;

	my ($type, $id) = $url =~ /^qobuz:(\w+):(\w+)$/;

	if ($type && $type eq 'album') {
		my $meta = $cache->get('albumInfo_' . $id) || {};
		return $meta->{image} if $meta->{image};
	}

	($id) = $class->crackUrl($url) unless $type && $id;
	my $meta = $cache->get('trackInfo_' . $id) || {};

	return Plugins::Qobuz::API::Common->getImageFromImagesHash($meta->{cover});
}

# Reading the FLAC header must never hang (the CDN sometimes sends a few bytes and closes the connection): a
# timeout for each read, and a deadline for the whole check. If the header can't be read, the track is asked
# again in the next lower format; if none works, getNextTrack fails and Lyrion goes on with the next track.
our $HEADER_TIMEOUT  = 10;
our $HEADER_DEADLINE = 15;
my @FALLBACK_FORMATS = (QOBUZ_STREAMING_FLAC_HIRES2, QOBUZ_STREAMING_FLAC_HIRES, QOBUZ_STREAMING_FLAC, QOBUZ_STREAMING_MP3);

# Lyrion asks this before opening the stream: a .flac track that had to fall back to mp3 must be played as mp3
sub formatOverride {
	my ($class, $song) = @_;
	return 'mp3' if $song->pluginData('fallbackMp3');
	return Slim::Music::Info::contentType($song->currentTrack);
}

sub getNextTrack {
	my ($class, $song, $successCb, $errorCb) = @_;

	my $url = $song->currentTrack()->url;

	# Get next track
	my ($id, $format) = $class->crackUrl($url);
	$song->pluginData(fallbackMp3 => 0);

	$class->_getStream($song, $id, $format, undef, $successCb, $errorCb);
}

# $formatId: undef for the format from the settings, or the lower format to try after a broken stream
sub _getStream {
	my ($class, $song, $id, $format, $formatId, $successCb, $errorCb) = @_;

	my $api = Plugins::Qobuz::Plugin::getAPIHandler($song->master);

	$api->getFileInfo(sub {
		my $streamData = shift;

		if ($streamData && ref $streamData) {
			my $isMp3 = ($streamData->{mime_type} || '') =~ /mpeg|mp3/i || ($formatId && $formatId == QOBUZ_STREAMING_MP3);

			$song->pluginData(mime => $streamData->{mime_type});

			$song->pluginData(samplesize => $streamData->{bit_depth});
			$song->pluginData(samplerate => $streamData->{sampling_rate});

			# what Qobuz really gives (may be lower than what was asked for)
			my $gotFormat = $streamData->{format_id} || $formatId;

			$api->getFileUrl(sub {
				my $streamUrl = shift;
				$song->streamUrl($streamUrl);

				if ($formatId && $isMp3 && $format =~ /fla?c/i) {
					# a .flac track played as mp3, see formatOverride
					$song->pluginData(fallbackMp3 => 1);
					$song->bitrate(MP3_BITRATE);
				}

				if (CAN_FLAC_SEEK && $format =~ /fla?c/i && !$isMp3 && $streamUrl && !ref $streamUrl) {
					$class->_readFlacHeader($song, $successCb, sub {
						my $error = shift;

						# don't keep the broken link: next time Qobuz is asked for a new one
						my $failed = $gotFormat || $formatId || $prefs->get('preferredFormat');
						$cache->remove("trackUrl_${id}_$failed") if $failed;
						$cache->remove("trackUrl_${id}_$formatId") if $formatId;

						my ($lower) = grep { $_ < ($failed || 0) } @FALLBACK_FORMATS;

						if ($lower) {
							$log->warn("Track $id: no FLAC header in format $failed ($error), trying format $lower");
							$class->_getStream($song, $id, $format, $lower, $successCb, $errorCb);
						}
						else {
							$log->error("Track $id: no FLAC header in format $failed ($error), giving up");
							$errorCb->('PROBLEM_OPENING_REMOTE_URL', 'Qobuz');
						}
					});
				}
				else {
					$successCb->();
				}
			}, $id, $format, $song->master, $formatId);
			return;
		}

		$errorCb->('Failed to get next track', 'Qobuz');
	}, $id, $format, undef, undef, $formatId);
}

# Read the FLAC header of the stream: calls $successCb once the header has been read, $failCb->($error) when it
# can't be (error, server closing early or never answering), exactly once and within $HEADER_DEADLINE seconds.
sub _readFlacHeader {
	my ($class, $song, $successCb, $failCb) = @_;

	my $streamUrl = $song->streamUrl;
	main::INFOLOG && $log->is_info && $log->info("Getting flac header information for: " . _maskUrl($streamUrl));

	my $http = Slim::Networking::Async::HTTP->new;
	my $done = 0;
	my $bytes = 0;
	my $deadline;

	my $finish = sub {
		my ($error) = @_;
		return if $done++;

		Slim::Utils::Timers::killTimers($http, $deadline);

		if ($error) {
			# stop listening to the server, if it is still connected
			if (my $socket = $http->socket) {
				Slim::Networking::Select::removeRead($socket);
				Slim::Networking::Select::removeError($socket);
				Slim::Networking::Select::removeWrite($socket);
			}
			$http->disconnect;
			$failCb->($error);
		}
		else {
			$successCb->();
		}
	};

	$deadline = sub { $finish->("no header after $HEADER_DEADLINE s ($bytes bytes)") };
	Slim::Utils::Timers::setTimer($http, Time::HiRes::time() + $HEADER_DEADLINE, $deadline);

	$http->send_request( {
		request     => HTTP::Request->new( GET => $streamUrl ),
		Timeout     => $HEADER_TIMEOUT,
		onStream    => sub {
			my ($self, $dataref, @pt) = @_;
			return 0 if $done;
			$bytes += length($$dataref // '');
			return Slim::Utils::Scanner::Remote::parseFlacHeader($self, $dataref, @pt);
		},
		# the body ended (server closed, or no more data for a while) before the header could be read
		onBody      => sub { $finish->("stream ended after $bytes bytes") },
		onError     => sub {
			my ($self, $error) = @_;
			$finish->($error || 'error');
		},
		passthrough => [ $song->track, { cb => sub { $finish->() } }, $streamUrl ],
	} );
}

# signed CDN links must not end up in the logs
sub _maskUrl {
	my $url = shift // '';
	$url =~ s/\?.*$/?.../;
	return $url;
}

sub crackUrl {
	my ($class, $url) = @_;

	return unless $url;

	my ($id, $format) = $url =~ m{^qobuz://(.+?)\.(mp3|flac)$};

	# compatibility with old urls without extension
	($id) = $url =~ m{^qobuz://([^\.]+)$} unless $id;
	($id) = $url =~ m{^https?://.*?eid=(\d+)} unless $id;

	return ($id, $format || Plugins::Qobuz::API::Common->getStreamingFormat($url));
}

sub audioScrobblerSource {
	# Scrobble as 'chosen by user' content
	return 'P';
}

1;
