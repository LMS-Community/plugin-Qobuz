package Plugins::Qobuz::Manage;

# Editing the user's Qobuz playlists and favorites: menus, and the CLI commands
#   qobuz playlists [owned:1] [user_id:<id>]
#   qobuz userplaylist tracks|create|update|delete|add|remove|move|subscribe|unsubscribe playlist_id:<id> ...
#   qobuz favorite ids|status|add|remove ...

use strict;

use Scalar::Util qw(blessed);

use Slim::Utils::Log;
use Slim::Utils::Strings qw(cstring);

use Plugins::Qobuz::API::Common;

my $log = logger('plugin.qobuz');

sub init {
#                                                                         |requires Client
#                                                                         |  |is a Query
#                                                                         |  |  |has Tags
#                                                                         |  |  |  |Function to call
#                                                                         C  Q  T  F
	Slim::Control::Request::addDispatch(['qobuz', 'playlists'],             [0, 1, 1, \&cliPlaylists]);
	Slim::Control::Request::addDispatch(['qobuz', 'userplaylist', '_action'],[0, 0, 1, \&cliPlaylist]);
	Slim::Control::Request::addDispatch(['qobuz', 'favorite', '_action'],  [0, 0, 1, \&cliFavorite]);
}

sub _api {
	my ($clientOrId) = @_;
	return Plugins::Qobuz::Plugin::getAPIHandler($clientOrId);
}

sub isOwner {
	my ($api, $playlist) = @_;
	return $playlist && $playlist->{owner} && defined $playlist->{owner}->{id} && $playlist->{owner}->{id} eq $api->userId ? 1 : 0;
}

sub canEdit {
	my ($api, $playlist) = @_;
	return isOwner($api, $playlist) || ($playlist && $playlist->{is_collaborative} ? 1 : 0);
}

sub isError {
	my ($result) = @_;
	return !$result || ref $result ne 'HASH' || ($result->{status} || '') eq 'error';
}

sub errorMessage {
	my ($result) = @_;
	return 'no response' unless $result && ref $result eq 'HASH';
	return $result->{message} || $result->{status} || 'error';
}

# the user's playlists (own, collaborative and followed), fresh from Qobuz when $fresh
sub userPlaylists {
	my ($api, $cb, $fresh) = @_;

	my $get = sub {
		$api->getUserPlaylists(sub {
			my $result = shift;
			my $items = $result && ref $result eq 'HASH' && $result->{playlists} ? $result->{playlists}->{items} : undef;
			$cb->($items && ref $items eq 'ARRAY' ? $items : undef);
		});
	};

	if ($fresh) {
		$api->getUserPlaylists(sub { $get->() }, undef, undef, { _cacheAction => Plugins::Qobuz::API::Common::QOBUZ_DELETE_CACHE() });
	}
	else {
		$get->();
	}
}

# Qobuz track ids out of Lyrion URLs (qobuz://<id>.flac and the like); other URLs are skipped
sub trackIdsFromUrls {
	my @ids;
	foreach my $url (@_) {
		next unless $url && $url =~ /^qobuz:/;
		my ($id) = Plugins::Qobuz::ProtocolHandler->crackUrl($url);
		push @ids, $id if $id;
	}
	return \@ids;
}

sub queueTrackIds {
	my ($client) = @_;
	return [] unless $client;
	return trackIdsFromUrls( map { blessed $_ ? $_->url : $_ } @{ Slim::Player::Playlist::playList($client) || [] } );
}

sub albumTrackIds {
	my ($api, $albumId, $cb) = @_;

	$api->getAlbum(sub {
		my $album = shift;
		my $tracks = $album && ref $album eq 'HASH' && $album->{tracks} ? $album->{tracks}->{items} : undef;
		$cb->( $tracks && ref $tracks eq 'ARRAY' && @$tracks ? [ map { $_->{id} } @$tracks ] : undef );
	}, $albumId);
}

# Qobuz's insert_before for moving the entry at $from to $to (both from 0): the position, from 1 and before
# the move, of the entry it goes before (count + 1 = the end). undef if there is nothing to do.
sub insertBefore {
	my ($count, $from, $to) = @_;

	return if $from < 0 || $from >= $count;
	$to = 0 if $to < 0;
	$to = $count - 1 if $to >= $count;
	return if $to == $from;

	# moving up: before the entry now at $to; moving down: before the entry now after $to
	return $to < $from ? $to + 1 : $to + 2;
}

sub _entries {
	my ($playlist) = @_;
	my $items = $playlist->{tracks} ? $playlist->{tracks}->{items} : undef;
	return $items && ref $items eq 'ARRAY' ? $items : [];
}

sub _list {
	my ($value) = @_;
	return [] unless defined $value && $value ne '';
	return [ grep { $_ ne '' } map { s/^\s+|\s+$//gr } split /,/, $value ];
}

# --- CLI
# Every command answers with status:ok, or status:error with error:<message> (and code:<n> from Qobuz).

sub _cliApi {
	my ($request) = @_;

	if (!Plugins::Qobuz::API::Common->hasAccount()) {
		_cliError($request, 'no Qobuz account');
		return;
	}

	my $userId = $request->getParam('user_id');
	if ($userId) {
		if (!Plugins::Qobuz::API::Common->getAccountData($userId)) {
			_cliError($request, "unknown user_id $userId");
			return;
		}
		return _api($userId);
	}

	my $api = _api($request->client());
	_cliError($request, 'no Qobuz account') unless $api;
	return $api;
}

sub _cliError {
	my ($request, $result) = @_;

	$result = { message => $result } unless ref $result;

	$request->addResult('status', 'error');
	$request->addResult('error', errorMessage($result));
	$request->addResult('code', $result->{code}) if $result->{code};
	$request->setStatusDone();
}

sub _cliOk {
	my ($request, %results) = @_;

	$request->addResult('status', 'ok');
	$request->addResult($_, $results{$_}) foreach sort keys %results;
	$request->setStatusDone();
}

sub _playlistResults {
	my ($api, $playlist) = @_;

	return (
		playlist_id      => $playlist->{id},
		name             => $playlist->{name},
		description      => $playlist->{description} // '',
		tracks_count     => $playlist->{tracks_count} || 0,
		duration         => $playlist->{duration} || 0,
		is_public        => $playlist->{is_public} ? 1 : 0,
		is_collaborative => $playlist->{is_collaborative} ? 1 : 0,
		owner_id         => $playlist->{owner} ? $playlist->{owner}->{id} : '',
		owner_name       => $playlist->{owner} ? $playlist->{owner}->{name} : '',
		owned            => isOwner($api, $playlist),
		editable         => canEdit($api, $playlist),
	);
}

# qobuz playlists [owned:1] [user_id:<id>]
sub cliPlaylists {
	my $request = shift;

	if ($request->isNotQuery([['qobuz'], ['playlists']])) {
		$request->setStatusBadDispatch();
		return;
	}

	my $api = _cliApi($request) || return;
	my $ownedOnly = $request->getParam('owned');

	$request->setStatusProcessing();

	userPlaylists($api, sub {
		my $playlists = shift;

		return _cliError($request, 'could not read the playlists') unless $playlists;

		my $i = 0;
		foreach my $playlist (@$playlists) {
			next if $ownedOnly && !canEdit($api, $playlist);

			my %r = _playlistResults($api, $playlist);
			$request->addResultLoop('playlists_loop', $i, $_, $r{$_}) foreach sort keys %r;
			$i++;
		}

		_cliOk($request, count => $i);
	}, 1);
}

my %PLAYLIST_ACTIONS = (
	tracks      => \&_cliPlaylistTracks,
	create      => \&_cliPlaylistCreate,
	update      => \&_cliPlaylistUpdate,
	delete      => \&_cliPlaylistDelete,
	add         => \&_cliPlaylistAdd,
	remove      => \&_cliPlaylistRemove,
	move        => \&_cliPlaylistMove,
	subscribe   => \&_cliPlaylistSubscribe,
	unsubscribe => \&_cliPlaylistSubscribe,
);

# qobuz userplaylist <action> ...
sub cliPlaylist {
	my $request = shift;

	my $action = $request->getParam('_action') || '';
	my $handler = $PLAYLIST_ACTIONS{$action};

	if ($request->isNotCommand([['qobuz'], ['userplaylist']]) || !$handler) {
		$request->setStatusBadDispatch();
		return;
	}

	my $api = _cliApi($request) || return;

	if ($action ne 'create' && ($request->getParam('playlist_id') || '') !~ /^\d+$/) {
		return _cliError($request, 'playlist_id missing or not a number');
	}

	$request->setStatusProcessing();
	$handler->($request, $api, $action);
}

# the playlist, fresh from Qobuz, after checking the user may change it
sub _editablePlaylist {
	my ($request, $api, $cb, $ownerOnly) = @_;

	my $playlistId = $request->getParam('playlist_id');

	$api->getPlaylist(sub {
		my $playlist = shift;

		return _cliError($request, $playlist) if isError($playlist);

		if ($ownerOnly ? !isOwner($api, $playlist) : !canEdit($api, $playlist)) {
			return _cliError($request, $ownerOnly ? 'not the owner of this playlist' : 'this playlist can not be changed by this user');
		}

		$cb->($playlist);
	}, $playlistId);
}


# qobuz userplaylist tracks playlist_id:<id>
sub _cliPlaylistTracks {
	my ($request, $api) = @_;

	$api->getPlaylist(sub {
		my $playlist = shift;

		return _cliError($request, $playlist) if isError($playlist);

		my $i = 0;
		foreach my $track (@{ _entries($playlist) }) {
			my $album = $track->{album} || {};
			my $artist = $track->{performer} ? $track->{performer}->{name} : ($album->{artist} ? $album->{artist}->{name} : '');

			my %r = (
				index             => $i,
				playlist_track_id => $track->{playlist_track_id},
				track_id          => $track->{id},
				title             => Plugins::Qobuz::API::Common->addVersionToTitle($track),
				artist            => $artist // '',
				album             => $album->{title} // '',
				album_id          => $album->{id} // '',
				duration          => $track->{duration} || 0,
				streamable        => $track->{streamable} ? 1 : 0,
				url               => Plugins::Qobuz::API::Common->getUrl(undef, $track),
			);
			$request->addResultLoop('tracks_loop', $i, $_, $r{$_}) foreach sort keys %r;
			$i++;
		}

		_cliOk($request, _playlistResults($api, $playlist), count => $i);
	}, $request->getParam('playlist_id'));
}

# qobuz userplaylist create name:<name> [description:<text>] [public:0|1] [collaborative:0|1]
#                       [track_ids:<id,id>] [album_id:<id>] [url:<qobuz://..>] [queue:1]
sub _cliPlaylistCreate {
	my ($request, $api) = @_;

	my $name = $request->getParam('name');
	return _cliError($request, 'name missing') unless defined $name && $name =~ /\S/;

	# collect the tracks first: if they can't be found, don't leave an empty playlist behind
	_cliTrackIds($request, $api, sub {
		my ($trackIds, $skipped) = @_;

		$api->createPlaylist(sub {
			my $playlist = shift;

			return _cliError($request, $playlist) if isError($playlist) || !$playlist->{id};

			return _cliOk($request, _playlistResults($api, $playlist), added => 0) unless $trackIds && @$trackIds;

			$api->addPlaylistTracks(sub {
				my $result = shift;

				if (isError($result)) {
					$request->addResult('playlist_id', $playlist->{id});
					return _cliError($request, $result);
				}

				_cliOk($request, _playlistResults($api, $result), added => scalar @$trackIds, skipped => $skipped || 0);
			}, $playlist->{id}, $trackIds, $request->getParam('duplicates'));
		}, {
			name             => $name,
			description      => $request->getParam('description'),
			# private unless asked otherwise
			is_public        => $request->getParam('public') // 0,
			is_collaborative => $request->getParam('collaborative'),
		});
	}, 1);
}

# qobuz userplaylist update playlist_id:<id> [name:<name>] [description:<text>] [public:0|1] [collaborative:0|1]
sub _cliPlaylistUpdate {
	my ($request, $api) = @_;

	my %args = (
		name             => $request->getParam('name'),
		description      => $request->getParam('description'),
		is_public        => $request->getParam('public'),
		is_collaborative => $request->getParam('collaborative'),
	);

	return _cliError($request, 'name can not be empty') if defined $args{name} && $args{name} !~ /\S/;
	return _cliError($request, 'nothing to change') unless grep { defined $args{$_} } keys %args;

	_editablePlaylist($request, $api, sub {
		$api->updatePlaylist(sub {
			my $playlist = shift;
			return _cliError($request, $playlist) if isError($playlist);
			_cliOk($request, _playlistResults($api, $playlist));
		}, { playlist_id => $request->getParam('playlist_id'), %args });
	}, 1);
}

# qobuz userplaylist delete playlist_id:<id>
sub _cliPlaylistDelete {
	my ($request, $api) = @_;

	_editablePlaylist($request, $api, sub {
		my $playlist = shift;

		$api->deletePlaylist(sub {
			my $result = shift;
			return _cliError($request, $result) if isError($result);
			_cliOk($request, playlist_id => $playlist->{id}, name => $playlist->{name});
		}, $playlist->{id});
	}, 1);
}

# The tracks named by track_ids:, album_id:, url: (any number of them, comma separated) and queue:1.
# $cb->(\@trackIds, $skippedCount). Without tracks: error (unless $optional).
sub _cliTrackIds {
	my ($request, $api, $cb, $optional) = @_;

	my @ids = @{ _list($request->getParam('track_ids')) };
	my $skipped = 0;

	my @urls = @{ _list($request->getParam('url')) };
	if (@urls) {
		my $fromUrls = trackIdsFromUrls(@urls);
		$skipped += @urls - @$fromUrls;
		push @ids, @$fromUrls;
	}

	if ($request->getParam('queue')) {
		my $client = $request->client();
		return _cliError($request, 'queue:1 needs a player') unless $client;

		my $count = scalar @{ Slim::Player::Playlist::playList($client) || [] };
		my $fromQueue = queueTrackIds($client);
		$skipped += $count - @$fromQueue;
		push @ids, @$fromQueue;
	}

	return _cliError($request, 'track ids must be numbers') if grep { !/^\d+$/ } @ids;

	my $done = sub {
		return _cliError($request, 'no Qobuz tracks given (track_ids, album_id, url or queue)') unless @ids || $optional;
		$cb->(\@ids, $skipped);
	};

	if (my $albumId = $request->getParam('album_id')) {
		return albumTrackIds($api, $albumId, sub {
			my $albumIds = shift;
			return _cliError($request, "album $albumId not found") unless $albumIds;
			push @ids, @$albumIds;
			$done->();
		});
	}

	$done->();
}

# qobuz userplaylist add playlist_id:<id> [track_ids:..] [album_id:..] [url:..] [queue:1] [duplicates:1]
sub _cliPlaylistAdd {
	my ($request, $api) = @_;

	_cliTrackIds($request, $api, sub {
		my ($trackIds, $skipped) = @_;

		_editablePlaylist($request, $api, sub {
			my $playlist = shift;
			my $before = $playlist->{tracks_count} || 0;

			$api->addPlaylistTracks(sub {
				my $result = shift;
				return _cliError($request, $result) if isError($result);

				my $after = $result->{tracks_count} || 0;
				_cliOk($request, _playlistResults($api, $result), added => $after - $before, skipped => $skipped);
			}, $playlist->{id}, $trackIds, $request->getParam('duplicates'));
		});
	});
}

# Entries named by playlist_track_ids:, index: (positions counted from 0) or track_ids: (every entry of the track)
sub _selectEntries {
	my ($request, $playlist) = @_;

	my $entries = _entries($playlist);
	my %selected;

	foreach my $id (@{ _list($request->getParam('playlist_track_ids')) }) {
		my ($entry) = grep { $_->{playlist_track_id} eq $id } @$entries;
		return (undef, "playlist_track_id $id is not in the playlist") unless $entry;
		$selected{$id} = 1;
	}

	foreach my $index (@{ _list($request->getParam('index')) }) {
		return (undef, "index $index is not in the playlist") unless $index =~ /^\d+$/ && $index < @$entries;
		$selected{ $entries->[$index]->{playlist_track_id} } = 1;
	}

	foreach my $trackId (@{ _list($request->getParam('track_ids')) }) {
		my @found = grep { $_->{id} eq $trackId } @$entries;
		return (undef, "track $trackId is not in the playlist") unless @found;
		$selected{ $_->{playlist_track_id} } = 1 foreach @found;
	}

	# in playlist order
	return [ map { $_->{playlist_track_id} } grep { $selected{$_->{playlist_track_id}} } @$entries ];
}

# qobuz userplaylist remove playlist_id:<id> (playlist_track_ids:..|index:..|track_ids:..)
sub _cliPlaylistRemove {
	my ($request, $api) = @_;

	_editablePlaylist($request, $api, sub {
		my $playlist = shift;

		my ($entries, $error) = _selectEntries($request, $playlist);
		return _cliError($request, $error) unless $entries;
		return _cliError($request, 'nothing to remove (playlist_track_ids, index or track_ids)') unless @$entries;

		$api->deletePlaylistTracks(sub {
			my $result = shift;
			return _cliError($request, $result) if isError($result);
			_cliOk($request, _playlistResults($api, $result), removed => scalar @$entries);
		}, $playlist->{id}, $entries);
	});
}

# qobuz userplaylist move playlist_id:<id> (index:<from>|playlist_track_id:<id>) toindex:<to>
sub _cliPlaylistMove {
	my ($request, $api) = @_;

	my $to = $request->getParam('toindex');
	return _cliError($request, 'toindex missing or not a number') unless defined $to && $to =~ /^\d+$/;

	_editablePlaylist($request, $api, sub {
		my $playlist = shift;
		my $entries = _entries($playlist);

		my $from = $request->getParam('index');
		if (defined(my $id = $request->getParam('playlist_track_id'))) {
			($from) = grep { $entries->[$_]->{playlist_track_id} eq $id } 0..$#$entries;
			return _cliError($request, "playlist_track_id $id is not in the playlist") unless defined $from;
		}
		return _cliError($request, 'index or playlist_track_id missing') unless defined $from && $from =~ /^\d+$/;
		return _cliError($request, "index $from is not in the playlist") if $from >= @$entries;

		my $insertBefore = insertBefore(scalar @$entries, $from, $to);
		return _cliOk($request, _playlistResults($api, $playlist), moved => 0) unless defined $insertBefore;

		$api->movePlaylistTracks(sub {
			my $result = shift;
			return _cliError($request, $result) if isError($result);
			_cliOk($request, _playlistResults($api, $result), moved => 1);
		}, $playlist->{id}, [ $entries->[$from]->{playlist_track_id} ], $insertBefore);
	});
}

# qobuz userplaylist subscribe|unsubscribe playlist_id:<id>
sub _cliPlaylistSubscribe {
	my ($request, $api, $action) = @_;

	my $method = $action eq 'subscribe' ? 'subscribePlaylist' : 'unsubscribePlaylist';

	$api->$method(sub {
		my $result = shift;
		return _cliError($request, $result) if isError($result);
		_cliOk($request, playlist_id => $request->getParam('playlist_id'));
	}, $request->getParam('playlist_id'));
}

my %FAVORITE_TYPES = (album => 'albums', track => 'tracks', artist => 'artists');

# qobuz favorite ids
# qobuz favorite status type:<album|track|artist|playlist> id:<id>
# qobuz favorite add|remove [album_ids:..] [track_ids:..] [artist_ids:..] [playlist_ids:..]
sub cliFavorite {
	my $request = shift;

	my $action = $request->getParam('_action') || '';

	if ($request->isNotCommand([['qobuz'], ['favorite']]) || $action !~ /^(?:ids|status|add|remove)$/) {
		$request->setStatusBadDispatch();
		return;
	}

	my $api = _cliApi($request) || return;

	if ($action eq 'status') {
		my $type = $request->getParam('type') || '';
		my $id   = $request->getParam('id');
		return _cliError($request, 'type must be album, track, artist or playlist') unless $FAVORITE_TYPES{$type} || $type eq 'playlist';
		return _cliError($request, 'id missing') unless defined $id && $id ne '';
	}

	$request->setStatusProcessing();

	if ($action eq 'ids' || $action eq 'status') {
		return _favoriteIds($api, sub {
			my ($ids, $error) = @_;
			return _cliError($request, $error) unless $ids;

			if ($action eq 'status') {
				my $type = $request->getParam('type');
				my $id   = $request->getParam('id');
				my $list = $ids->{ $FAVORITE_TYPES{$type} || 'playlists' };
				return _cliOk($request, type => $type, id => $id, favorite => (grep { $_ eq $id } @$list) ? 1 : 0);
			}

			_cliOk($request, map { ("${_}_ids" => join(',', @{ $ids->{"${_}s"} })) } qw(album track artist playlist));
		});
	}

	my %ids = map { $_ => _list($request->getParam("${_}_ids")) } qw(album track artist playlist);
	return _cliError($request, 'nothing given (album_ids, track_ids, artist_ids or playlist_ids)') unless grep { @{ $ids{$_} } } keys %ids;
	return _cliError($request, 'ids must not contain spaces') if grep { /\s/ } map { @$_ } values %ids;

	my @steps;

	if (grep { @{ $ids{$_} } } qw(album track artist)) {
		my %args = map { ("${_}_ids" => join(',', @{ $ids{$_} })) } grep { @{ $ids{$_} } } qw(album track artist);
		my $method = $action eq 'add' ? 'createFavorite' : 'deleteFavorite';
		push @steps, sub { my $next = shift; $api->$method(sub { $next->(shift || {}) }, \%args) };
	}

	foreach my $playlistId (@{ $ids{playlist} }) {
		my $method = $action eq 'add' ? 'subscribePlaylist' : 'unsubscribePlaylist';
		push @steps, sub { my $next = shift; $api->$method(sub { $next->(shift || {}) }, $playlistId) };
	}

	# $result is undef only for the first call; an empty hash (no response at all) counts as an error
	my $run;
	$run = sub {
		my $result = shift;

		if (defined $result && (!%$result || isError($result))) {
			undef $run;
			return _cliError($request, $result);
		}

		if (my $step = shift @steps) {
			return $step->($run);
		}

		undef $run;
		_cliOk($request, map { @{ $ids{$_} } ? ("${_}_ids" => join(',', @{ $ids{$_} })) : () } qw(album track artist playlist));
	};

	$run->();
}

# { albums => [...], tracks => [...], artists => [...], playlists => [...] } - playlists = followed playlists
sub _favoriteIds {
	my ($api, $cb) = @_;

	$api->getUserFavoriteIds(sub {
		my $favorites = shift;

		return $cb->(undef, 'could not read the favorites') unless $favorites && ref $favorites eq 'HASH';

		userPlaylists($api, sub {
			my $playlists = shift;
			return $cb->(undef, 'could not read the playlists') unless $playlists;

			$cb->({
				albums    => [ map { "$_" } @{ $favorites->{albums} || [] } ],
				tracks    => [ map { "$_" } @{ $favorites->{tracks} || [] } ],
				artists   => [ map { "$_" } @{ $favorites->{artists} || [] } ],
				playlists => [ map { "$_->{id}" } grep { !isOwner($api, $_) } @$playlists ],
			});
		}, 1);
	}, { _cacheAction => Plugins::Qobuz::API::Common::QOBUZ_REFRESH_CACHE() });
}

# --- Menus

sub _message {
	my ($cb, $text, $nextWindow) = @_;

	$cb->({ items => [{
		name        => $text,
		showBriefly => 1,
		nextWindow  => $nextWindow || 'parent',
	}] });
}

sub _resultMessage {
	my ($client, $cb, $result, $nextWindow) = @_;

	if (isError($result)) {
		$log->warn('Qobuz refused the change: ' . errorMessage($result));
		return _message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_ERROR', errorMessage($result)), 'parent');
	}

	_message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_DONE'), $nextWindow);
}

# Items to put on top of "My Playlists"
sub userPlaylistsMenuItems {
	my ($client) = @_;

	my @items = ({
		name  => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_CREATE'),
		type  => 'search',
		url   => \&_menuCreate,
		passthrough => [{}],
	});

	push @items, {
		name  => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_CREATE_FROM_QUEUE'),
		type  => 'search',
		url   => \&_menuCreate,
		passthrough => [{ queue => 1 }],
	} if $client && @{ queueTrackIds($client) };

	return @items;
}

sub _menuCreate {
	my ($client, $cb, $params, $args) = @_;

	my $name = $params->{search};
	return _message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_ERROR', 'name missing')) unless defined $name && $name =~ /\S/;

	my $api = _api($client);
	my @trackIds = @{ $args->{track_ids} || [] };
	push @trackIds, @{ queueTrackIds($client) } if $args->{queue};

	my $create = sub {
		$api->createPlaylist(sub {
			my $playlist = shift;

			return _resultMessage($client, $cb, $playlist) if isError($playlist) || !@trackIds;

			$api->addPlaylistTracks(sub {
				_resultMessage($client, $cb, shift, 'grandparent');
			}, $playlist->{id}, \@trackIds);
		}, { name => $name, is_public => 0 });
	};

	if (my $albumId = $args->{album_id}) {
		return albumTrackIds($api, $albumId, sub {
			push @trackIds, @{ shift || [] };
			$create->();
		});
	}

	$create->();
}

# Item at the end of a playlist's track list: manage it (own or collaborative playlist), or follow/unfollow it
sub playlistMenuItem {
	my ($client, $playlist, $cb) = @_;

	my $api = _api($client);

	return $cb->() unless $playlist && ref $playlist eq 'HASH' && $playlist->{id};

	if (canEdit($api, $playlist)) {
		return $cb->({
			name  => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_MANAGE'),
			image => 'html/images/playlists.png',
			url   => \&_menuManage,
			passthrough => [{ playlist_id => $playlist->{id} }],
		});
	}

	userPlaylists($api, sub {
		my $playlists = shift || [];
		my $following = grep { $_->{id} eq $playlist->{id} } @$playlists;

		$cb->({
			name  => cstring($client, $following ? 'PLUGIN_QOBUZ_PLAYLIST_UNFOLLOW' : 'PLUGIN_QOBUZ_PLAYLIST_FOLLOW'),
			image => 'html/images/favorites.png',
			url   => \&_menuFollow,
			passthrough => [{ playlist_id => $playlist->{id}, follow => $following ? 0 : 1 }],
			nextWindow => 'parent',
		});
	});
}

sub _menuFollow {
	my ($client, $cb, $params, $args) = @_;

	my $api = _api($client);
	my $method = $args->{follow} ? 'subscribePlaylist' : 'unsubscribePlaylist';

	$api->$method(sub {
		_resultMessage($client, $cb, shift, 'grandparent');
	}, $args->{playlist_id});
}

sub _menuManage {
	my ($client, $cb, $params, $args) = @_;

	my $api = _api($client);

	$api->getPlaylist(sub {
		my $playlist = shift;

		return _resultMessage($client, $cb, $playlist) if isError($playlist);

		my $id = $playlist->{id};
		my $owner = isOwner($api, $playlist);
		my @items;

		if ($owner) {
			push @items, {
				name => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_RENAME') . ' (' . $playlist->{name} . ')',
				type => 'search',
				url  => \&_menuUpdate,
				passthrough => [{ playlist_id => $id, field => 'name' }],
			},{
				name => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_DESCRIPTION'),
				type => 'search',
				url  => \&_menuUpdate,
				passthrough => [{ playlist_id => $id, field => 'description' }],
			},{
				name => cstring($client, $playlist->{is_public} ? 'PLUGIN_QOBUZ_PLAYLIST_MAKE_PRIVATE' : 'PLUGIN_QOBUZ_PLAYLIST_MAKE_PUBLIC'),
				url  => \&_menuUpdate,
				passthrough => [{ playlist_id => $id, field => 'is_public', value => $playlist->{is_public} ? 0 : 1 }],
				nextWindow => 'parent',
			};
		}

		push @items, {
			name => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_ADD_QUEUE'),
			url  => \&_menuAdd,
			passthrough => [{ playlist_id => $id, queue => 1 }],
			nextWindow => 'parent',
		} if $client && @{ queueTrackIds($client) };

		my $entries = _entries($playlist);
		push @items, {
			name  => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_EDIT_TRACKS'),
			items => [ map { _entryItem($client, $playlist, $_, scalar @$entries) } 0..$#$entries ],
		} if @$entries;

		push @items, {
			name  => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_DELETE'),
			items => [{
				name => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_DELETE_CONFIRM', $playlist->{name}),
				url  => \&_menuDelete,
				passthrough => [{ playlist_id => $id }],
				nextWindow => 'grandparent',
			}],
		} if $owner;

		$cb->({ items => \@items });
	}, $args->{playlist_id});
}

sub _entryItem {
	my ($client, $playlist, $index, $count) = @_;

	my $track = _entries($playlist)->[$index];
	my $title = Plugins::Qobuz::API::Common->addVersionToTitle($track);
	my $artist = $track->{performer} ? $track->{performer}->{name} : '';
	my %base = (playlist_id => $playlist->{id}, playlist_track_id => $track->{playlist_track_id}, index => $index);

	my @actions;
	push @actions, [ 'PLUGIN_QOBUZ_PLAYLIST_MOVE_TOP', 0 ], [ 'PLUGIN_QOBUZ_PLAYLIST_MOVE_UP', $index - 1 ] if $index > 0;
	push @actions, [ 'PLUGIN_QOBUZ_PLAYLIST_MOVE_DOWN', $index + 1 ], [ 'PLUGIN_QOBUZ_PLAYLIST_MOVE_BOTTOM', $count - 1 ] if $index < $count - 1;

	return {
		name  => ($index + 1) . '. ' . $title . ($artist ? " - $artist" : ''),
		image => Plugins::Qobuz::API::Common->getImageFromImagesHash($track->{album} ? $track->{album}->{image} : undef),
		items => [
			(map { {
				name => cstring($client, $_->[0]),
				url  => \&_menuMove,
				passthrough => [{ %base, toindex => $_->[1] }],
				nextWindow => 'grandparent',
			} } @actions),
			{
				name => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_REMOVE_TRACK'),
				url  => \&_menuRemove,
				passthrough => [{ %base }],
				nextWindow => 'grandparent',
			},
		],
	};
}

sub _menuUpdate {
	my ($client, $cb, $params, $args) = @_;

	my $value = exists $args->{value} ? $args->{value} : $params->{search};
	return _message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_ERROR', 'name missing'))
		if $args->{field} eq 'name' && !(defined $value && $value =~ /\S/);

	_api($client)->updatePlaylist(sub {
		_resultMessage($client, $cb, shift, 'grandparent');
	}, { playlist_id => $args->{playlist_id}, $args->{field} => $value // '' });
}

sub _menuDelete {
	my ($client, $cb, $params, $args) = @_;

	_api($client)->deletePlaylist(sub {
		_resultMessage($client, $cb, shift, 'grandparent');
	}, $args->{playlist_id});
}

sub _menuAdd {
	my ($client, $cb, $params, $args) = @_;

	my $api = _api($client);
	my @trackIds = @{ $args->{track_ids} || [] };
	push @trackIds, @{ queueTrackIds($client) } if $args->{queue};

	my $add = sub {
		return _message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_EMPTY_QUEUE')) unless @trackIds;
		$api->addPlaylistTracks(sub {
			_resultMessage($client, $cb, shift, 'grandparent');
		}, $args->{playlist_id}, \@trackIds);
	};

	if (my $albumId = $args->{album_id}) {
		return albumTrackIds($api, $albumId, sub {
			push @trackIds, @{ shift || [] };
			$add->();
		});
	}

	$add->();
}

# remove or move an entry, after checking that the playlist still has it where the menu showed it
sub _checkedEntry {
	my ($client, $cb, $args, $then) = @_;

	my $api = _api($client);

	$api->getPlaylist(sub {
		my $playlist = shift;
		return _resultMessage($client, $cb, $playlist) if isError($playlist);

		my $entries = _entries($playlist);
		my $entry = $entries->[$args->{index}];

		if (!$entry || $entry->{playlist_track_id} ne $args->{playlist_track_id}) {
			return _message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_ERROR', 'the playlist has changed'));
		}

		$then->($api, $playlist, scalar @$entries);
	}, $args->{playlist_id});
}

sub _menuRemove {
	my ($client, $cb, $params, $args) = @_;

	_checkedEntry($client, $cb, $args, sub {
		my ($api) = @_;
		$api->deletePlaylistTracks(sub {
			_resultMessage($client, $cb, shift, 'grandparent');
		}, $args->{playlist_id}, [ $args->{playlist_track_id} ]);
	});
}

sub _menuMove {
	my ($client, $cb, $params, $args) = @_;

	_checkedEntry($client, $cb, $args, sub {
		my ($api, $playlist, $count) = @_;

		my $insertBefore = insertBefore($count, $args->{index}, $args->{toindex});
		return _message($cb, cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_DONE')) unless defined $insertBefore;

		$api->movePlaylistTracks(sub {
			_resultMessage($client, $cb, shift, 'grandparent');
		}, $args->{playlist_id}, [ $args->{playlist_track_id} ], $insertBefore);
	});
}

# "Add to Qobuz playlist" for a track (track_ids) or a release (album_id): the user's editable playlists,
# and a new playlist
sub addToPlaylistItem {
	my ($client, $args, $label) = @_;

	return {
		name  => cstring($client, $label || 'PLUGIN_QOBUZ_PLAYLIST_ADD_TO'),
		image => 'html/images/playlists.png',
		url   => \&_menuChoosePlaylist,
		passthrough => [ $args ],
	};
}

sub _menuChoosePlaylist {
	my ($client, $cb, $params, $args) = @_;

	my $api = _api($client);

	userPlaylists($api, sub {
		my $playlists = shift || [];

		my @items = map { {
			name  => $_->{name},
			image => Plugins::Qobuz::API::Common->getPlaylistImage($_),
			url   => \&_menuAdd,
			passthrough => [{ %$args, playlist_id => $_->{id} }],
			nextWindow => 'parent',
		} } grep { canEdit($api, $_) } @$playlists;

		unshift @items, {
			name => cstring($client, 'PLUGIN_QOBUZ_PLAYLIST_NEW_WITH'),
			type => 'search',
			url  => \&_menuCreate,
			passthrough => [ $args ],
		};

		$cb->({ items => \@items });
	});
}

1;
