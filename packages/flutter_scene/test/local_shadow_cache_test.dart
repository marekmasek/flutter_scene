// Covers LocalShadowCache's planning: which spot and point lights keep their
// static casters in cached tiles, and when those tiles must render again.

import 'package:flutter_scene/scene.dart';
import 'package:flutter_scene/src/render/local_shadow_cache.dart';
import 'package:flutter_scene/src/render/point_shadow.dart';
import 'package:flutter_scene/src/render/spot_shadow.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';

PointLightComponent _point({bool cache = true, Vector3? at}) {
  final node = Node(localTransform: Matrix4.translation(at ?? Vector3.zero()));
  final component = PointLightComponent(
    PointLight(range: 10.0, castsShadow: true, cacheStaticShadows: cache),
  );
  node.addComponent(component);
  return component;
}

SpotLightComponent _spot({bool cache = true}) {
  final node = Node(localTransform: Matrix4.translation(Vector3(0, 3, 0)));
  final component = SpotLightComponent(
    SpotLight(range: 10.0, castsShadow: true, cacheStaticShadows: cache),
  );
  node.addComponent(component);
  return component;
}

void main() {
  late LocalShadowCache cache;
  setUp(() => cache = LocalShadowCache());

  LocalShadowCachePlan plan({
    List<PointLightComponent> points = const [],
    List<SpotLightComponent> spots = const [],
    int signature = 1,
    int tileSize = 1024,
  }) {
    final pointFrame = collectPointShadows(points);
    final spotFrame = collectSpotShadows(spots);
    return cache.plan(
      spots: spotFrame,
      points: pointFrame,
      spotTileSizes: [for (final _ in spotFrame?.casters ?? []) tileSize],
      pointTileSizes: [for (final _ in pointFrame?.casters ?? []) tileSize],
      staticSignature: signature,
    );
  }

  test('lights cache only when they ask to', () {
    final p = plan(
      points: [
        _point(),
        _point(cache: false, at: Vector3(2, 0, 0)),
      ],
      spots: [_spot(cache: false)],
    );
    expect(p.points[0], isNotNull);
    expect(p.points[1], isNull);
    expect(p.spots, [null]);
    expect(p.refreshes, [p.points[0]]);
    expect(cache.length, 1);
  });

  test('nothing caching gives an empty plan', () {
    final p = plan(points: [_point(cache: false)]);
    expect(p.isEmpty, isTrue);
    expect(p.refreshes, isEmpty);
  });

  test('a point light keeps two tiles and six face matrices', () {
    final p = plan(points: [_point()]);
    final entry = p.points[0]!;
    expect(entry.tiles, hasLength(kPointShadowTilesPerLight));
    expect(entry.matrices, hasLength(kPointShadowFaces));
    final spotEntry = plan(spots: [_spot()]).spots[0]!;
    expect(spotEntry.tiles, hasLength(1));
    expect(spotEntry.matrices, hasLength(1));
  });

  test('a still light renders its static casters once', () {
    final point = _point();
    final spot = _spot();
    expect(plan(points: [point], spots: [spot]).refreshes, hasLength(2));
    for (var i = 0; i < 5; i++) {
      expect(plan(points: [point], spots: [spot]).refreshes, isEmpty);
    }
  });

  test('moving a light renders it again', () {
    final point = _point();
    final other = _point(at: Vector3(4, 0, 0));
    plan(points: [point, other]);
    point.node.localTransform = Matrix4.translation(Vector3(0.5, 0, 0));
    final p = plan(points: [point, other]);
    expect(p.refreshes, [p.points[0]]);
  });

  test('turning a spot renders it again', () {
    final spot = _spot();
    plan(spots: [spot]);
    spot.light.direction = Vector3(0.3, -1, 0).normalized();
    expect(plan(spots: [spot]).refreshes, hasLength(1));
  });

  test('a changed static caster set renders every caching light', () {
    final point = _point();
    final spot = _spot();
    plan(points: [point], spots: [spot]);
    expect(
      plan(points: [point], spots: [spot], signature: 2).refreshes,
      hasLength(2),
    );
  });

  test('shadow parameters render it again', () {
    final point = _point();
    plan(points: [point]);
    point.light.shadowNear = 0.2;
    expect(plan(points: [point]).refreshes, hasLength(1));
    point.light.shadowCasterFaces = ShadowCasterFaces.back;
    expect(plan(points: [point]).refreshes, hasLength(1));
    point.light.shadowCasterChannelMask = 0x01;
    expect(plan(points: [point]).refreshes, hasLength(1));
    point.light.range = 5.0;
    expect(plan(points: [point]).refreshes, hasLength(1));
    expect(plan(points: [point]).refreshes, isEmpty);
  });

  test('a new tile size makes the tiles afresh', () {
    final point = _point();
    final entry = plan(points: [point]).points[0]!;
    entry.tiles[0] = null; // stands for a texture the pass made
    final p = plan(points: [point], tileSize: 512);
    expect(p.refreshes, [entry]);
    expect(entry.tileSize, 512);
    expect(entry.tiles, everyElement(isNull));
  });

  test('turning caching off drops the light', () {
    final point = _point();
    plan(points: [point]);
    point.light.cacheStaticShadows = false;
    expect(plan(points: [point]).points, [null]);
    expect(cache.length, 0);
  });

  test('a light that stops casting is released after a while', () {
    final point = _point();
    final other = _point(at: Vector3(4, 0, 0));
    plan(points: [point, other]);
    for (var i = 0; i <= LocalShadowCache.keepFrames; i++) {
      plan(points: [other]);
    }
    expect(cache.length, 1);
    // Back within the window it would have kept its tiles.
    final again = plan(points: [point, other]);
    expect(again.refreshes, [again.points[0]]);
  });

  test('an entry whose render was cut short renders again', () {
    final point = _point();
    final entry = plan(points: [point]).points[0]!;
    entry.hasContent = false; // as the pass does after deferred pipelines
    expect(plan(points: [point]).refreshes, [entry]);
  });

  test('face quadrants tile a point light\'s two atlas tiles', () {
    const size = 1024;
    final seen = <String>{};
    for (var f = 0; f < kPointShadowFaces; f++) {
      final q = pointFaceQuadrant(f, size);
      expect(q.size, size ~/ 2);
      expect(q.tile, f ~/ 4);
      expect(seen.add('${q.tile} ${q.x} ${q.y}'), isTrue);
    }
    expect(pointFaceQuadrant(0, size), (tile: 0, x: 0, y: 0, size: 512));
    expect(pointFaceQuadrant(3, size), (tile: 0, x: 512, y: 512, size: 512));
    expect(pointFaceQuadrant(5, size), (tile: 1, x: 512, y: 0, size: 512));
  });
}
