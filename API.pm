package Plugins::Qobuz::API;

use strict;
use base qw(Slim::Utils::Accessor);

use File::Spec::Functions qw(catdir);
use FindBin qw($Bin);

use JSON::XS qw(decode_json);
use List::Util qw(min max);
use URI::Escape qw(uri_escape_utf8);
use Digest::MD5 qw(md5_hex);
use Scalar::Util qw(blessed);

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::Qobuz::API::Common;

use constant URL_EXPIRY => 60 * 10;       # Streaming URLs are short lived

# bump the second parameter if you decide to change the schema of cached data
my $cache = Plugins::Qobuz::API::Common->getCache();
my $prefs = preferences('plugin.qobuz');
my $log = logger('plugin.qobuz');

my %apiClients;

{
	__PACKAGE__->mk_accessor( rw => qw(
		client
		userId
	) );
}

sub new {
	my ($class, $args) = @_;

	if (!$args->{client} && !$args->{userId}) {
		return;
	}

	my $client = $args->{client};
	my $userId = $args->{userId} || $prefs->client($client)->get('userId') || return;

	if (my $apiClient = $apiClients{$userId}) {
		return $apiClient;
	}

	my $self = $apiClients{$userId} = $class->SUPER::new();
	$self->client($client);
	$self->userId($userId);

	# update our profile ASAP
	$self->updateUserdata();

	return $self;
}

my ($aid, $as);

sub init {
	($aid, $as) = Plugins::Qobuz::API::Common->init(@_);
}

sub login {
	my ($class, $username, $password, $cb) = @_;

	if ( !($username && $password) ) {
		$cb->() if $cb;
		return;
	}

	$class->_get('user/login', sub {
		my $result = shift;

		main::INFOLOG && $log->is_info && !$log->is_info && $log->info(Data::Dump::dump($result));

		my ($token, $user_id);
		if ( ! ($result && ($token = $result->{user_auth_token}) && $result->{user} && ($user_id = $result->{user}->{id})) ) {
			$log->warn('Failed to get token');
			$cb->() if $cb;
			return;
		}

		my $accounts = $prefs->get('accounts') || {};

			$accounts->{$user_id} = {
			token => $token,
			userdata => $result->{user},
		};

		$prefs->set('accounts', $accounts);

		$cb->($token) if $cb;
	},{
		username => $username,
		password => $password,
		device_manufacturer_id => preferences('server')->get('server_uuid'),
		_nocache => 1,
	});
}

sub updateUserdata {
	my ($self, $cb) = @_;

	$self->_get('user/get', sub {
		my $result = shift;

		if ($result && ref $result eq 'HASH') {
			my $userdata = Plugins::Qobuz::API::Common->getUserdata($self->userId);

			foreach my $k (keys %$result) {
				$userdata->{$k} = $result->{$k} if defined $result->{$k};
			}

			$prefs->save();
		}

		$cb->($result) if $cb;
	},{
		user_id => $self->userId,
		_nocache => 1,
	})
}

sub search {
	my ($self, $cb, $search, $type, $args) = @_;

	$args ||= {};

	$search = lc($search);

	main::INFOLOG && $log->info('Search : ' . $search);

	my $key = uri_escape_utf8("search_${search}_${type}_") . ($args->{_dontPreCache} || 0);

	if ( my $cached = $cache->get($key) ) {
		$cb->($cached);
		return;
	}

	$args->{limit} ||= QOBUZ_DEFAULT_LIMIT;
	$args->{_ttl}  ||= QOBUZ_EDITORIAL_EXPIRY;
	$args->{query} ||= $search;
	$args->{type}  ||= $type if $type && $type =~ /(?:albums|artists|tracks|playlists)/;

	$self->_get('catalog/search', sub {
		my $results = shift;

		if ( !$args->{_dontPreCache} ) {
			$self->_precacheArtistPictures($results->{artists}->{items}) if $results && $results->{artists};

			$results->{albums}->{items} = _precacheAlbum($results->{albums}->{items}) if $results->{albums};

			$results->{tracks}->{items} = _precacheTracks($results->{tracks}->{items}) if $results->{tracks}->{items};
		}

		$cache->set($key, $results, 300);

		$cb->($results);
	}, $args);
}

sub getArtist {
	my ($self, $cb, $artistId) = @_;

	$self->_get('artist/get', sub {
		my $results = shift;

		if ( $results && (my $images = $results->{image}) ) {
			my $pic = Plugins::Qobuz::API::Common->getImageFromImagesHash($images);
			$self->_precacheArtistPictures([
				{ id => $artistId, picture => $pic }
			]) if $pic;
		}

		$results->{albums}->{items} = _precacheAlbum($results->{albums}->{items}) if $results->{albums};

		$cb->($results) if $cb;
	}, {
		artist_id => $artistId,
		extra     => 'albums',
		limit     => QOBUZ_DEFAULT_LIMIT,
	});
}

sub getLabel {
	my ($self, $cb, $labelId) = @_;

	$self->_get('label/get', sub {
		my $results = shift;

		$results->{albums}->{items} = _precacheAlbum($results->{albums}->{items}) if $results->{albums};

		$cb->($results) if $cb;
	}, {
		label_id => $labelId,
		extra     => 'albums',
		limit     => QOBUZ_DEFAULT_LIMIT,
	});
}

sub getArtistPicture {
	my ($self, $artistId) = @_;

	my $url = $cache->get('artistpicture_' . $artistId) || '';

	$self->_precacheArtistPictures([{ id => $artistId }]) unless $url;

	return $url;
}

sub getSimilarArtists {
	my ($self, $cb, $artistId) = @_;

	$self->_get('artist/getSimilarArtists', sub {
		my $results = shift;

		$self->_precacheArtistPictures($results->{artists}->{items}) if $results && $results->{artists};

		$cb->($results);
	}, {
		artist_id => $artistId,
		limit     => 100,	# max. is 100
	});
}

sub getGenres {
	my ($self, $cb, $genreId) = @_;

	my $params = {};
	$params->{parent_id} = $genreId if $genreId;

	$self->_get('genre/list', $cb, $params);
}

sub getAlbum {
	my ($self, $cb, $albumId) = @_;

	$self->_pagingGet('album/get', sub {
		my $album = shift;

		($album) = @{_precacheAlbum([$album])} if $album;

		$cb->($album);
	},{
		limit      => QOBUZ_USERDATA_LIMIT,
		_extractor  => 'tracks',
		_maxKey     => 'tracks',
		_limitKey   => 'tracks',
		album_id => $albumId,
	});
}

sub getFeaturedAlbums {
	my ($self, $cb, $type, $genreId) = @_;

	my $args = {
		type     => $type,
		limit    => QOBUZ_DEFAULT_LIMIT,
		_ttl     => QOBUZ_EDITORIAL_EXPIRY,
	};

	$args->{genre_id} = $genreId if $genreId;

	$self->_get('album/getFeatured', sub {
		my $albums = shift;

		$albums->{albums}->{items} = _precacheAlbum($albums->{albums}->{items}) if $albums->{albums};

		$cb->($albums);
	}, $args);
}

sub getUserPurchases {
	my ($self, $cb, $limit) = @_;

	$self->_get('purchase/getUserPurchases', sub {
		my $purchases = shift;

		$purchases->{albums}->{items} = _precacheAlbum($purchases->{albums}->{items}) if $purchases->{albums};
		$purchases->{tracks}->{items} = _precacheTracks($purchases->{tracks}->{items}) if $purchases->{tracks};

		$cb->($purchases);
	},{
		limit    => $limit || QOBUZ_USERDATA_LIMIT,
		_ttl     => QOBUZ_USER_DATA_EXPIRY,
		_user_cache => 1,
		_use_token => 1,
	});
}

sub getUserPurchasesIds {
	my ($self, $cb) = @_;

	$self->_get('purchase/getUserPurchasesIds', sub {
		$cb->(@_) if $cb;
	},{
		_user_cache => 1,
		_use_token => 1,
	})
}

sub checkPurchase {
	my ($self, $type, $id, $cb) = @_;

	$self->getUserPurchasesIds(sub {
		my ($purchases) = @_;

		$type = $type . 's';

		if ( $purchases && ref $purchases && $purchases->{$type} && ref $purchases->{$type} && (my $items = $purchases->{$type}->{items}) ) {
			if ( $items && ref $items && scalar @$items ) {
				$cb->(
					(grep { $_->{id} =~ /^\Q$id\E$/i } @$items)
					? 1
					: 0
				);
				return;
			}
		}

		$cb->();
	});
}

sub getUserFavorites {
	my ($self, $cb, $args) = @_;

	my $params = {
		limit      => QOBUZ_USERDATA_LIMIT,
		_extractor => sub {
			my ($favorites) = @_;
			my $collectedFavorites;

			map {
				my $offset = $_;
				if ($collectedFavorites) {
					foreach my $category (qw(albums artists tracks)) {
						push @{$collectedFavorites->{$category}->{items}}, @{$favorites->{$offset}->{$category}->{items}};
					}
				}
				else {
					$collectedFavorites = $favorites->{$offset};
				}
			} sort {
				$a <=> $b
			} keys %$favorites;

			return $collectedFavorites;
		},
		_maxKey   => sub {
			my ($favorites) = @_;
			return max($favorites->{albums}->{total}, $favorites->{artists}->{total}, $favorites->{tracks}->{total});
		},
		_ttl       => QOBUZ_USER_DATA_EXPIRY,
		_use_token => 1,
	};
	foreach (keys %$args) {
		$params->{$_} = $args->{$_};
	}

	$self->_pagingGet('favorite/getUserFavorites', sub {
		my ($favorites) = @_;

		$favorites->{albums}->{items} = _precacheAlbum($favorites->{albums}->{items}) if $favorites->{albums};
		$favorites->{tracks}->{items} = _precacheTracks($favorites->{tracks}->{items}) if $favorites->{tracks};

		$cb->($favorites);
	}, $params);
}

sub getUserFavoriteIds {
	my ($self, $cb, $args) = @_;

	my $params = {
		_ttl => QOBUZ_USER_DATA_EXPIRY,
		_user_cache => 1,
		_use_token => 1,
	};
	foreach (keys %$args) {
		$params->{$_} = $args->{$_};
	}

	$self->_get('favorite/getUserFavoriteIds', sub {
		my ($favoriteIds) = @_;

		$cb->($favoriteIds);
	}, $params);
}

sub getUserFavoriteStatus {
	my ($self, $cb, $args) = @_;

	my $params = {
		_ttl => QOBUZ_USER_DATA_EXPIRY,
		_user_cache => 1,
		_use_token => 1,
	};
	foreach (keys %$args) {
		$params->{$_} = $args->{$_};
	}

	$self->_get('favorite/status', sub {
		my ($favoriteStatus) = @_;

		$cb->($favoriteStatus);
	}, $params);
}

sub createFavorite {
	my ($self, $cb, $args) = @_;

	my $params = {
		_user_cache => 1,
		_nocache => 1,
		_errorDetails => 1,
	};
	foreach (keys %$args) {
		$params->{$_} = $args->{$_};
	}

	$self->_get('favorite/create', sub {
		$cb->(shift);
		$self->getUserFavorites( sub{}, { _cacheAction => QOBUZ_DELETE_CACHE } );
		$self->getUserFavoriteIds( sub{}, { _cacheAction => QOBUZ_DELETE_CACHE } );
		$self->getUserFavoriteStatus( sub{}, { type => 'album', item_id => $args->{album_ids}, _cacheAction => QOBUZ_DELETE_CACHE } ) if $args->{album_ids};
		$self->getUserFavoriteStatus( sub{}, { type => 'artist', item_id => $args->{artist_ids}, _cacheAction => QOBUZ_DELETE_CACHE } ) if $args->{artist_ids};
		$self->getUserFavoriteStatus( sub{}, { type => 'track', item_id => $args->{track_ids}, _cacheAction => QOBUZ_DELETE_CACHE } ) if $args->{track_ids};
	}, $params);
}

sub deleteFavorite {
	my ($self, $cb, $args) = @_;

	my $params = {
		_user_cache => 1,
		_nocache => 1,
		_errorDetails => 1,
	};
	foreach (keys %$args) {
		$params->{$_} = $args->{$_};
	}

	$self->_get('favorite/delete', sub {
		$cb->(shift);
		$self->getUserFavorites( sub{}, { _cacheAction => QOBUZ_DELETE_CACHE } );
		$self->getUserFavoriteIds( sub{}, { _cacheAction => QOBUZ_DELETE_CACHE } );
		$self->getUserFavoriteStatus( sub{}, { type => 'album', item_id => $args->{album_ids}, _cacheAction => QOBUZ_DELETE_CACHE } ) if $args->{album_ids};
		$self->getUserFavoriteStatus( sub{}, { type => 'artist', item_id => $args->{artist_ids}, _cacheAction => QOBUZ_DELETE_CACHE } ) if $args->{artist_ids};
		$self->getUserFavoriteStatus( sub{}, { type => 'track', item_id => $args->{track_ids}, _cacheAction => QOBUZ_DELETE_CACHE } ) if $args->{track_ids};
	}, $params);
}

sub getUserPlaylists {
	my ($self, $cb, $user, $limit, $extraArgs) = @_;

	my $sortPlaylists = $prefs->get('sortPlaylists') || 0;

	$self->_get('playlist/getUserPlaylists', sub {
		my $playlists = shift;

		if ($sortPlaylists == 1) {  # sort alphabetically
			$playlists->{playlists}->{items} = [ sort {
				lc($a->{name}) cmp lc($b->{name})
			} @{$playlists->{playlists}->{items} || []} ] if $playlists && ref $playlists && $playlists->{playlists} && ref $playlists->{playlists};
		}

		$cb->($playlists);
	}, {
		username => $user || Plugins::Qobuz::API::Common->username($self->userId),
		limit    => $limit || QOBUZ_USERDATA_LIMIT,
		_ttl     => QOBUZ_USER_DATA_EXPIRY,
		_user_cache => 1,
		_use_token => 1,
		%{ $extraArgs || {} },
	});
}

sub getPublicPlaylists {
	my ($self, $cb, $type, $genreId, $tags) = @_;

	my $args = {
		type  => $type =~ /(?:last-created|editor-picks)/ ? $type : 'editor-picks',
		limit => QOBUZ_USERDATA_LIMIT,
		_ttl  => QOBUZ_EDITORIAL_EXPIRY,
		_extractor => 'playlists',
		_maxKey    => 'playlists',
		_limitKey  => 'playlists',
		_use_token => 1,
	};

	$args->{genre_ids} = $genreId if $genreId;
	$args->{tags} = $tags if $tags;

	$self->_pagingGet('playlist/getFeatured', $cb, $args);
}

sub getPlaylistTracks {
	my ($self, $cb, $playlistId) = @_;

	$self->_pagingGet('playlist/get', sub {
		my $tracks = shift;

		$tracks->{tracks}->{items} = _precacheTracks($tracks->{tracks}->{items});

		$cb->($tracks);
	}, _playlistTracksParams($playlistId));
}

sub _playlistTracksParams {
	my ($playlistId) = @_;

	return {
		playlist_id => $playlistId,
		extra       => 'tracks',
		limit       => QOBUZ_USERDATA_LIMIT,
		_extractor  => 'tracks',
		_maxKey     => 'tracks',
		_limitKey   => 'tracks',
		_ttl        => QOBUZ_USER_DATA_EXPIRY,
		_use_token  => 1,
	};
}

# --- Editing the user's playlists
# Every callback gets Qobuz's response, or { status => 'error', code => ..., message => ... }.

# track ids sent per playlist/addTracks call
use constant PLAYLIST_ADD_BATCH => 50;

# The playlist with all its tracks and their playlist_track_id (needed to remove or move tracks). Never cached.
sub getPlaylist {
	my ($self, $cb, $playlistId) = @_;

	my $params = _playlistTracksParams($playlistId);
	delete $params->{_ttl};
	$params->{_nocache} = 1;
	$params->{_errorDetails} = 1;

	$self->_pagingGet('playlist/get', sub {
		my $playlist = shift;
		$cb->($playlist && ref $playlist eq 'HASH' && $playlist->{id} ? $playlist : _error($playlist));
	}, $params);
}

sub createPlaylist {
	my ($self, $cb, $args) = @_;

	$self->_write('playlist/create', sub {
		my $result = shift;
		$self->_playlistChanged();
		$cb->($result);
	}, {
		name => $args->{name},
		_playlistFlags($args),
	});
}

sub updatePlaylist {
	my ($self, $cb, $args) = @_;

	$self->_write('playlist/update', sub {
		my $result = shift;
		$self->_playlistChanged($args->{playlist_id});
		$cb->($result);
	}, {
		playlist_id => $args->{playlist_id},
		(defined $args->{name} ? (name => $args->{name}) : ()),
		_playlistFlags($args),
	});
}

sub deletePlaylist {
	my ($self, $cb, $playlistId) = @_;

	$self->_write('playlist/delete', sub {
		my $result = shift;
		$self->_playlistChanged($playlistId);
		$cb->($result);
	}, {
		playlist_id => $playlistId,
	});
}

# Unless $allowDuplicates, tracks already in the playlist are left out.
sub addPlaylistTracks {
	my ($self, $cb, $playlistId, $trackIds, $allowDuplicates) = @_;

	return $cb->(_error(undef, 'no tracks')) unless $trackIds && @$trackIds;

	# with no_duplicate=true Qobuz refuses the whole call (409) if any track is in the playlist already
	if (!$allowDuplicates) {
		return $self->getPlaylist(sub {
			my $playlist = shift;
			return $cb->($playlist) if ($playlist->{status} || '') eq 'error';

			my %seen = map { ($_->{id} => 1) } @{ $playlist->{tracks}->{items} || [] };
			my @new = grep { !$seen{$_}++ } @$trackIds;

			return $cb->($playlist) unless @new;

			$self->_addPlaylistTracks($cb, $playlistId, \@new, 0);
		}, $playlistId);
	}

	$self->_addPlaylistTracks($cb, $playlistId, $trackIds, 1);
}

sub _addPlaylistTracks {
	my ($self, $cb, $playlistId, $trackIds, $allowDuplicates) = @_;

	my @ids = @$trackIds;
	my @batches;
	push @batches, [ splice @ids, 0, PLAYLIST_ADD_BATCH ] while @ids;

	my $addBatch;
	$addBatch = sub {
		my $batch = shift @batches;

		$self->_write('playlist/addTracks', sub {
			my $result = shift;

			# 409: a track was added meanwhile - nothing of this batch was added, but it's not an error
			my $nothingAdded = !$allowDuplicates && ($result->{status} || '') eq 'error'
				&& (($result->{code} || 0) == 409 || ($result->{message} || '') =~ /^409\b/);

			if (@batches && ($result->{id} || $nothingAdded)) {
				return $addBatch->();
			}

			undef $addBatch;
			$self->_playlistChanged($playlistId);

			return $self->getPlaylist($cb, $playlistId) if $nothingAdded;

			$cb->($result);
		}, {
			playlist_id  => $playlistId,
			track_ids    => join(',', @$batch),
			no_duplicate => $allowDuplicates ? 'false' : 'true',
		});
	};

	$addBatch->();
}

# $playlistTrackIds: the entries' playlist_track_id, not the track ids
sub deletePlaylistTracks {
	my ($self, $cb, $playlistId, $playlistTrackIds) = @_;

	return $cb->(_error(undef, 'no tracks')) unless $playlistTrackIds && @$playlistTrackIds;

	$self->_write('playlist/deleteTracks', sub {
		my $result = shift;
		$self->_playlistChanged($playlistId);
		$cb->($result);
	}, {
		playlist_id        => $playlistId,
		playlist_track_ids => join(',', @$playlistTrackIds),
	});
}

# $insertBefore: position (from 1) of the entry the moved entries go before, count + 1 for the end
sub movePlaylistTracks {
	my ($self, $cb, $playlistId, $playlistTrackIds, $insertBefore) = @_;

	return $cb->(_error(undef, 'no tracks')) unless $playlistTrackIds && @$playlistTrackIds;

	$self->_write('playlist/updateTracksPosition', sub {
		my $result = shift;
		$self->_playlistChanged($playlistId);
		$cb->($result);
	}, {
		playlist_id        => $playlistId,
		playlist_track_ids => join(',', @$playlistTrackIds),
		insert_before      => $insertBefore,
	});
}

sub subscribePlaylist {
	my ($self, $cb, $playlistId) = @_;

	$self->_write('playlist/subscribe', sub {
		my $result = shift;
		$self->_playlistChanged();
		$cb->($result);
	}, { playlist_id => $playlistId });
}

sub unsubscribePlaylist {
	my ($self, $cb, $playlistId) = @_;

	$self->_write('playlist/unsubscribe', sub {
		my $result = shift;
		$self->_playlistChanged();
		$cb->($result);
	}, { playlist_id => $playlistId });
}

sub _playlistFlags {
	my ($args) = @_;

	my %flags;
	$flags{description} = $args->{description} if defined $args->{description};

	foreach (qw(is_public is_collaborative)) {
		next unless defined $args->{$_} && $args->{$_} ne '';
		$flags{$_} = $args->{$_} ? 'true' : 'false';
	}

	return %flags;
}

# drop the cached list of playlists, and the cached tracks of a changed playlist
sub _playlistChanged {
	my ($self, $playlistId) = @_;

	$self->getUserPlaylists(sub {}, undef, undef, { _cacheAction => QOBUZ_DELETE_CACHE });

	return unless $playlistId;

	# the same pages getPlaylistTracks reads
	for (my $offset = 0; $offset < QOBUZ_USERDATA_LIMIT; $offset += QOBUZ_LIMIT) {
		my $params = _playlistTracksParams($playlistId);
		$params->{limit} = QOBUZ_LIMIT;
		$params->{offset} = $offset if $offset;
		$params->{_cacheAction} = QOBUZ_DELETE_CACHE;
		$self->_get('playlist/get', sub {}, $params);
	}
}

sub _write {
	my ($self, $url, $cb, $params) = @_;

	$params ||= {};
	$params->{_nocache}      = 1;
	$params->{_use_token}    = 1;
	$params->{_errorDetails} = 1;

	$self->_get($url, sub {
		my $result = shift;
		$cb->($result && ref $result eq 'HASH' ? $result : _error($result));
	}, $params);
}

sub _error {
	my ($result, $message) = @_;

	return $result if $result && ref $result eq 'HASH' && ($result->{status} || '') eq 'error';

	return {
		status  => 'error',
		message => $message || 'no response from Qobuz',
	};
}

sub getTags {
	my ($self, $cb) = @_;

	$self->_get('playlist/getTags', sub {
		my $result = shift;

		my $tags = [];

		if ($result && ref $result && $result->{tags} && ref $result->{tags}) {
			$tags = [ grep {
				$_->{id} && $_->{name};
			} map {
				my $name = eval { decode_json($_->{name_json}) };
				{
					featured_tag_id => $_->{featured_tag_id},
					id => $_->{slug},
					name => $name
				};
			} @{$result->{tags}} ];
		}

		$cb->($tags);
	},{
		_use_token => 1
	});
}

sub getTrackInfo {
	my ($self, $cb, $trackId) = @_;

	return $cb->() unless $trackId;

	if ($trackId =~ /^http/i) {
		$trackId = $cache->get("trackId_$trackId");
	}

	my $meta = $cache->get('trackInfo_' . $trackId);

	if ($meta) {
		$cb->($meta);
		return $meta;
	}

	$self->_get('track/get', sub {
		my $meta = shift || { id => $trackId };

		$meta = precacheTrack($meta);

		$cb->($meta);
	},{
		track_id => $trackId
	});
}

# $formatId (optional): ask for this Qobuz format (27, 7, 6 or 5) instead of the one from the settings, eg. a lower
# one when the CDN delivers a broken file (see ProtocolHandler::getNextTrack)
sub getFileUrl {
	my ($self, $cb, $trackId, $format, $client, $formatId) = @_;

	my $maxSupportedSamplerate = min(map {
		$_->maxSupportedSamplerate
	} grep {
		$_->maxSupportedSamplerate
	} $client->syncGroupActiveMembers);

	$self->getFileInfo($cb, $trackId, $format, 'url', $maxSupportedSamplerate, $formatId);
}

sub getFileInfo {
	my ($self, $cb, $trackId, $format, $urlOnly, $maxSupportedSamplerate, $formatId) = @_;

	$cb->() unless $trackId;

	if ($trackId =~ /^http/i) {
		$trackId = $cache->get("trackId_$trackId");
	}

	my $preferredFormat = $formatId;

	if ($preferredFormat) {
		# the caller knows which format it wants
	}
	elsif ($format =~ /fl.c/i) {
		$preferredFormat = $prefs->get('preferredFormat');
		if ($preferredFormat < QOBUZ_STREAMING_FLAC_HIRES || ($maxSupportedSamplerate && $maxSupportedSamplerate < 48_000)) {
			$preferredFormat = QOBUZ_STREAMING_FLAC;
		}
		elsif ($preferredFormat > QOBUZ_STREAMING_FLAC_HIRES) {
			if ($maxSupportedSamplerate && $maxSupportedSamplerate <= 96_000) {
				$preferredFormat = QOBUZ_STREAMING_FLAC_HIRES;
			}
		}
	}
	elsif ($format =~ /mp3/i) {
		$preferredFormat = QOBUZ_STREAMING_MP3 ;
	}

	$preferredFormat ||= $prefs->get('preferredFormat') || QOBUZ_STREAMING_MP3;

	if ( my $cached = $self->getCachedFileInfo($trackId, $urlOnly, $preferredFormat) ) {
		$cb->($cached);
		return $cached
	}

	$self->_get('track/getFileUrl', sub {
		my $track = shift;

		if ($track) {
			my $url = delete $track->{url};

			# cache urls for a short time only
			$cache->set("trackUrl_${trackId}_${preferredFormat}", $url, URL_EXPIRY);
			$cache->set("trackId_$url", $trackId, QOBUZ_DEFAULT_EXPIRY);
			$cache->set("fileInfo_${trackId}_${preferredFormat}", $track, QOBUZ_DEFAULT_EXPIRY);
			$track = $url if $urlOnly;
		}

		$cb->($track);
	},{
		track_id   => $trackId,
		format_id  => $preferredFormat,
		_ttl       => URL_EXPIRY,
		_sign      => 1,
		_use_token => 1,
	});
}

# this call is synchronous, as it's only working on cached data
sub getCachedFileInfo {
	my ($class, $trackId, $urlOnly, $preferredFormat) = @_;

	$preferredFormat ||= $prefs->get('preferredFormat');

	if ($trackId =~ /^http/i) {
		$trackId = $cache->get("trackId_$trackId");
	}

	return $cache->get($urlOnly ? "trackUrl_${trackId}_$preferredFormat" : "fileInfo_${trackId}_$preferredFormat");
}

my @artistsToLookUp;
my $artistLookup;
sub _precacheArtistPictures {
	my ($self, $artists) = @_;

	return unless $artists && ref $artists eq 'ARRAY';

	foreach my $artist (@$artists) {
		my $key = 'artistpicture_' . $artist->{id};
		if ($artist->{picture}) {
			$cache->set($key, $artist->{picture}, -1);
		}
		elsif (!$cache->get($key)) {
			push @artistsToLookUp, $artist->{id};
		}
	}

	$self->_lookupArtistPicture() if @artistsToLookUp && !$artistLookup;
}

sub _lookupArtistPicture {
	my ($self) = @_;

	if ( !scalar @artistsToLookUp ) {
		$artistLookup = 0;
	}
	else {
		$artistLookup = 1;
		$self->getArtist(sub { $self->_lookupArtistPicture() }, shift @artistsToLookUp);
	}
}

sub _get {
	my ( $self, $url, $cb, $params ) = @_;

	# need to get a token first?
	my $token = '';

	if ($url ne 'user/login' && blessed $self) {
		$token = Plugins::Qobuz::API::Common->getToken($self->userId);
		if ( !$token ) {
			$log->error('No or invalid user session');
			return $cb->();
		}
	}

	$params->{user_auth_token} = $token if delete $params->{_use_token};

	$params ||= {};

	my @query;
	while (my ($k, $v) = each %$params) {
		next if $k =~ /^_/;		# ignore keys starting with an underscore
		push @query, $k . '=' . uri_escape_utf8($v);
	}

	push @query, "app_id=$aid";

	# signed requests - see
	# https://github.com/Qobuz/api-documentation#signed-requests-authentification-
	if ($params->{_sign}) {
		my $signature = $url;
		$signature =~ s/\///;

		$signature .= join('', sort map {
			my $v = $_;
			$v =~ s/=//;
			$v;
		} grep {
			$_ !~ /(?:app_id|user_auth_token)/
		} @query);

		my $ts = time;
		$signature = md5_hex($signature . $ts . $as);

		push @query, "request_ts=$ts", "request_sig=$signature";

		$params->{_nocache} = 1;
	}

	$url = QOBUZ_BASE_URL . $url . '?' . join('&', sort @query);

	if (main::INFOLOG && $log->is_info) {
		my $data = $url;
		$data =~ s/(?:$aid|$token)//g;
		$log->info($data);
	}

	my $cacheKey = $url . ($params->{_user_cache} ? $self->userId : '');

	if ($params->{_cacheAction}) {
		$cache->remove($cacheKey);
		if ( $params->{_cacheAction} != QOBUZ_REFRESH_CACHE ) {
			$cb->();
			return;
		}
	}


	if (!$params->{_nocache} && (my $cached = $cache->get($cacheKey))) {
		if ( main::DEBUGLOG && $log->is_debug ) {
			$log->debug("found cached response: " . Data::Dump::dump($cached));
		}
		elsif ( main::INFOLOG && $log->is_info && $url =~ /album\/get\?/ ) {
			$log->info("found cached response: " . Data::Dump::dump($cached));
		}
		$cb->($cached);
		return;
	}

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $response = shift;

			my $result = eval { decode_json($response->content) };

			$@ && $log->error($@);
			if ( main::DEBUGLOG && $log->is_debug && $url !~ /getFileUrl/i ) {
				$log->debug(Data::Dump::dump($result));
			}
			elsif ( main::INFOLOG && $log->is_info && $url =~ /album\/get\?/ ) {
				$log->info(Data::Dump::dump($result));
			}

			if ($result && !$params->{_nocache}) {
				if ( !($params->{album_id}) || ( $result->{release_date_stream} && $result->{release_date_stream} lt Slim::Utils::DateTime::shortDateF(time, "%Y-%m-%d") ) ) {
					$cache->set($cacheKey, $result, $params->{_ttl} || QOBUZ_DEFAULT_EXPIRY);
				}
			}

			$cb->($result);
		},
		sub {
			my ($http, $error, $response) = @_;

			$log->warn("Error: $error");
			main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($http));

			# write calls want to know why Qobuz refused: its error responses come with a JSON body
			if ($params->{_errorDetails}) {
				my $result = $response ? eval { decode_json($response->content) } : undef;
				$result = {} unless $result && ref $result eq 'HASH';
				$result->{message} ||= $error;
				$result->{status} = 'error';
				return $cb->($result);
			}

			$cb->();
		},
		{
			timeout => 15,
		},
	)->get($url, 'X-User-Auth-Token' => $token, 'X-App-Id' => $aid);
}

sub _pagingGet {
	my ( $self, $url, $cb, $params ) = @_;

	my $limit = $params->{limit};
	$params->{limit} = min($params->{limit}, QOBUZ_LIMIT);

	my $getMaxFn = ref $params->{_maxKey} ? delete $params->{_maxKey} : sub {
		my ($results) = @_;
		$results->{$params->{_maxKey}}->{total};
	};

	my $getLimitFn = ref $params->{_limitKey} ? delete $params->{_limitKey} : sub { if ($params->{_limitKey}) {
		my $results = shift;
		$results->{$params->{_limitKey}}->{limit};
	} };

	my $extractorFn = ref $params->{_extractor} ? delete $params->{_extractor} : sub {
		my ($results) = @_;
		my $extractor = $params->{_extractor};

		my $collector;
		map {
			if ($collector) {
				push @{$collector->{$extractor}->{items}}, @{$results->{$_}->{$extractor}->{items}};
			}
			else {
				$collector = $results->{$_};
			}
		} sort {
			$a <=> $b
		} keys %$results;

		return $collector;
	};

	$self->_get($url, sub {
		my ($result) = @_;

		my $total = $getMaxFn->($result) || QOBUZ_LIMIT;
		my $count = $getLimitFn->($result) || $params->{limit};
		$params->{limit} = $count if ( $count < $params->{limit} );

		main::DEBUGLOG && $log->is_debug && $log->debug("Need another page? " . Data::Dump::dump({
			total => $total,
			pageSize => $params->{limit},
			requested => $limit
		}));

		if ($total > $params->{limit} && $limit > $params->{limit}) {
			my $chunks = {};

			for (my $offset = $params->{limit}; $offset <= min($total, $limit); $offset += $params->{limit}) {
				my $params2 = Storable::dclone($params);
				$params2->{offset} = $offset;

				$chunks->{$offset} = $params2;
			}

			my $results = {
				0 => $result
			};

			while (my ($id, $params) = each %$chunks) {
				$self->_get($url, sub {
					$results->{$id} = shift;
					delete $chunks->{$id};

					if (!scalar keys %$chunks) {
						$cb->($extractorFn->($results));
					}
				}, $params);
			}
		}
		else {
			$cb->($extractorFn->({ 0 => $result }));
		}
	}, $params);
}

sub aid { $aid }

1;
