use strict;
use warnings;
use Test::More;
use Time::HiRes 'time';
use Mojolicious::Lite;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojo::SlackRTM;

# Fake Slack: calls 1-2 -> 429, call 3 -> 429 + Retry-After: 5, then 200.
# The first websocket is dropped by the server right after "hello".
my ( @calls, $port, $ws_count );
get '/api/rtm.connect' => sub {
    my $c = shift;
    push @calls, time;
    my $n = @calls;
    return $c->render( status => 429, json => { ok => 0, error => 'ratelimited' } ) if $n <= 2;
    if ( $n == 3 ) {
        $c->res->headers->header( 'Retry-After' => 5 );
        return $c->render( status => 429, json => { ok => 0, error => 'ratelimited' } );
    }
    $c->render( json => { ok => 1, url => "ws://127.0.0.1:$port/ws" } );
};
websocket '/ws' => sub {
    my $c = shift;
    $ws_count++;
    $c->send( { json => { type => 'hello' } } );
    $c->finish if $ws_count == 1;
};
app->log->level('fatal');

my $daemon = Mojo::Server::Daemon->new( app => app, listen => ['http://127.0.0.1'], silent => 1, inactivity_timeout => 60, keep_alive_timeout => 60 );
$daemon->start;
$port = $daemon->ports->[0];
$Mojo::SlackRTM::SLACK_URL = "http://127.0.0.1:$port/api";

my $slack = Mojo::SlackRTM->new( token => 'fake' );
my @warn;
$slack->log->level('warn');
$slack->log->unsubscribe('message')->on( message => sub { push @warn, $_[2] } );

my $hello = 0;
$slack->on( hello => sub { Mojo::IOLoop->stop if ++$hello == 2 } );
Mojo::IOLoop->timer( 30 => sub { Mojo::IOLoop->stop } );
$slack->connect;
Mojo::IOLoop->start;

is $hello, 2, 'connected twice (initial + after server drop)';
is scalar @calls, 5, '5 rtm.connect calls';
my @gap = map { $calls[$_] - $calls[ $_ - 1 ] } 1 .. $#calls;
diag sprintf 'gaps: %s', join ', ', map { sprintf '%.2fs', $_ } @gap;
cmp_ok abs( $gap[0] - 1 ), '<', 0.4, '1st retry after ~1s';
cmp_ok abs( $gap[1] - 2 ), '<', 0.4, '2nd retry after ~2s (backoff doubled)';
cmp_ok abs( $gap[2] - 5 ), '<', 0.4, '3rd retry after ~5s (Retry-After beats 4s backoff)';
cmp_ok abs( $gap[3] - 1 ), '<', 0.4, 'after a successful connect the delay is back to ~1s';
like $warn[0], qr/rtm\.connect\?token=XXX: 429/, 'warning names rtm.connect and hides the token';
done_testing;
