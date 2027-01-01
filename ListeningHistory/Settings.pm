package Plugins::ListeningHistory::Settings;

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.listeninghistory');

sub name { return Slim::Web::HTTP::CSRF->protectName('PLUGIN_LH') }

sub page { return Slim::Web::HTTP::CSRF->protectURI('plugins/ListeningHistory/settings.html') }

sub prefs { return ($prefs, qw(played_threshold session_gap_min retention_days)) }

1;
