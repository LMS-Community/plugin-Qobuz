package Plugins::Qobuz::Manage;

# Menus to edit the user's Qobuz playlists: create, rename, delete, add/remove/move tracks, follow/unfollow.

use strict;

use Scalar::Util qw(blessed);

use Slim::Utils::Log;
use Slim::Utils::Strings qw(cstring);

use Plugins::Qobuz::API::Common;

my $log = logger('plugin.qobuz');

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
