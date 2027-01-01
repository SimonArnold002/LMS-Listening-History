package Plugins::ListeningHistory::HomeExtras;

# Material Skin home-page shelf: the latest entries (Browse::homeShelf). One HomeExtraBase
# subclass, registered from Plugin::postinitPlugin only when Material can take it.

use strict;
use base qw(Plugins::MaterialSkin::HomeExtraBase);

use Slim::Utils::Prefs;

use Plugins::ListeningHistory::Browse;
use Plugins::ListeningHistory::Sources;

sub initPlugin {
    my ($class) = @_;
    $class->SUPER::initPlugin(
        feed  => \&feed,
        tag   => 'LHHome',
        extra => {
            title       => 'PLUGIN_LH',
            icon        => Plugins::ListeningHistory::Browse::ICON(),
            needsPlayer => 1,   # the shelf gives no answer without one
        },
    );
}

sub feed {
    my ($client, $cb, $args) = @_;
    Plugins::ListeningHistory::Browse::homeShelf($client, $cb, $args);
}

# Material's multi-disc mark on library albums with more than one disc, when LMS groups discs (its
# own rule). Put on here because LMS's menus don't pass `overlay` on; Material 6.5.1+ also asks
# which disc to play on a row that has it.
sub handleExtra {
    my ($class, $client, $cb, $args) = @_;

    $class->SUPER::handleExtra($client, sub {
        my $results = shift;
        if (preferences('server')->get('groupdiscs')) {
            # A row that opens a library album has its id in its go action.
            my @albums = grep { $_->{actions}{go} && $_->{actions}{go}{params}{album_id} } @{ $results->{item_loop} || [] };
            my $known  = Plugins::ListeningHistory::Sources::libraryAlbums(map { $_->{actions}{go}{params}{album_id} } @albums);
            for my $row (@albums) {
                $row->{overlay} = 'album-multi' if ($known->{ $row->{actions}{go}{params}{album_id} }{disccount} || 1) > 1;
            }
        }
        $cb->($results);
    }, $args);
}

1;
