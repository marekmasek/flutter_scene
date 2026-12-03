import 'package:flutter_scene/src/gpu/gpu.dart' as gpu;
import 'package:vector_math/vector_math.dart';

import 'package:flutter_scene/src/light.dart';
import 'package:flutter_scene/src/render/point_shadow.dart';
import 'package:flutter_scene/src/render/shadow_atlas_layout.dart';
import 'package:flutter_scene/src/render/spot_shadow.dart';

/// One spot or point light's cached static-caster shadow: a persistent
/// texture per atlas tile the light takes (one for a spot, two for a point
/// light's six cube faces), holding only the `shadowStatic` casters, and what
/// it was rendered with.
class LocalShadowCacheEntry {
  /// The persistent tile textures, one per atlas tile of the light, allocated
  /// lazily by the shadow pass on the entry's first refresh (kept out of
  /// [LocalShadowCache.plan] so the planning logic stays GPU-free).
  final List<gpu.Texture?> tiles = [];

  /// The tile edge the textures were made at; a new edge (a new resolution,
  /// or the atlas halving local shadows to fit) makes them afresh.
  int tileSize = 0;

  /// The world -> clip matrix of each face (one for a spot, six for a point
  /// light) the content was rendered with. They hold the light's position,
  /// direction, cone and clip range, so any change to those re-renders.
  final List<Matrix4> matrices = [];

  /// The static-content signature the tiles were rendered with.
  int renderedSignature = 0;

  /// The caster faces and channels the tiles were rendered with.
  ShadowCasterFaces casterFaces = ShadowCasterFaces.front;
  int casterChannelMask = 0xFF;

  /// Whether the tiles hold content rendered with the current parameters.
  bool hasContent = false;

  /// The frame the entry was last planned in, to drop lights that stopped
  /// casting.
  int lastUsedFrame = 0;
}

/// The cached tiles of a frame's spot and point shadows: an entry per caster
/// slot, or null for a light that does not cache (it renders every caster
/// every frame), and the entries to render static casters into first.
class LocalShadowCachePlan {
  LocalShadowCachePlan({
    required this.spots,
    required this.points,
    required this.refreshes,
    required this.cache,
  });

  /// The cache that made this plan (owns the tiles' depth and spare tiles).
  final LocalShadowCache cache;

  /// Per spot slot, its cache entry or null.
  final List<LocalShadowCacheEntry?> spots;

  /// Per point slot, its cache entry or null.
  final List<LocalShadowCacheEntry?> points;

  /// The entries whose static tiles must render this frame.
  final List<LocalShadowCacheEntry> refreshes;

  /// Whether any light caches its shadow this frame.
  bool get isEmpty =>
      spots.every((entry) => entry == null) &&
      points.every((entry) => entry == null);
}

/// Cross-frame cache for the static casters of spot and point light shadows
/// ([SpotLight.cacheStaticShadows], [PointLight.cacheStaticShadows]).
///
/// A light whose shadow caches renders its static casters
/// ([RenderItem.shadowStatic]) into persistent tiles only when the light
/// moves or turns, its shadow parameters or tile size change, or the static
/// caster set changes; each frame then copies those tiles into the atlas and
/// draws just the dynamic casters on top. A point light's shadow is six depth
/// passes over the whole scene, so a still lamp in a still room goes from six
/// passes a frame to none.
///
/// A stale tile always refreshes on the frame it went stale (unlike the
/// directional cascades, which may lag a frame or two), so cached shadows are
/// never out of date.
class LocalShadowCache {
  final Map<Object, LocalShadowCacheEntry> _entries = {};
  int _frame = 0;

  // Tile textures of released entries, by edge, for the next light to cast
  // (the lights given shadows change as the camera walks). Every refresh
  // clears a tile, so any tile of an edge serves any light.
  final Map<int, List<gpu.Texture>> _spareTiles = {};

  /// The most spare tiles kept per edge.
  static const int maxSpareTiles = 2 * kPointShadowTilesPerLight;

  // One depth attachment per tile edge, which every refresh clears. Kept for
  // as long as the cache lives, as backends cache a framebuffer per color
  // texture and a tile must keep the depth it was first rendered with (see
  // [DirectionalShadowCache.tileDepth]).
  final Map<int, gpu.Texture> _depths = {};

  /// The depth attachment for tiles of edge [size], made by [make] the first
  /// time.
  gpu.Texture depthFor(int size, gpu.Texture Function() make) =>
      _depths.putIfAbsent(size, make);

  /// A spare tile texture of edge [size], or null to make one.
  gpu.Texture? takeSpareTile(int size) {
    final spares = _spareTiles[size];
    if (spares == null || spares.isEmpty) return null;
    return spares.removeLast();
  }

  void _release(LocalShadowCacheEntry entry) {
    for (final tile in entry.tiles) {
      if (tile == null) continue;
      final spares = _spareTiles.putIfAbsent(entry.tileSize, () => []);
      if (spares.length < maxSpareTiles) spares.add(tile);
    }
    entry.tiles.fillRange(0, entry.tiles.length, null);
  }

  /// How many frames a light may go without casting before its tiles are
  /// released.
  static const int keepFrames = 60;

  /// The number of lights with cached tiles (for tests and stats).
  int get length => _entries.length;

  /// Plans this frame's cached spot and point tiles. [spotTileSizes] and
  /// [pointTileSizes] are each slot's atlas tile edge.
  LocalShadowCachePlan plan({
    required SpotShadowFrame? spots,
    required PointShadowFrame? points,
    required List<int> spotTileSizes,
    required List<int> pointTileSizes,
    required int staticSignature,
  }) {
    _frame++;
    final refreshes = <LocalShadowCacheEntry>[];
    LocalShadowCacheEntry? use(
      Object key, {
      required bool enabled,
      required List<Matrix4> matrices,
      required int tileCount,
      required int tileSize,
      required ShadowCasterFaces faces,
      required int channelMask,
    }) {
      if (!enabled) {
        final dropped = _entries.remove(key);
        if (dropped != null) _release(dropped);
        return null;
      }
      final entry = _entries.putIfAbsent(key, LocalShadowCacheEntry.new);
      entry.lastUsedFrame = _frame;
      if (entry.tileSize != tileSize || entry.tiles.length != tileCount) {
        _release(entry);
        entry.tiles
          ..clear()
          ..addAll(List<gpu.Texture?>.filled(tileCount, null));
        entry.tileSize = tileSize;
        entry.hasContent = false;
      }
      final fresh =
          entry.hasContent &&
          entry.renderedSignature == staticSignature &&
          entry.casterFaces == faces &&
          entry.casterChannelMask == channelMask &&
          _sameMatrices(entry.matrices, matrices);
      if (!fresh) {
        entry.matrices
          ..clear()
          ..addAll([for (final m in matrices) Matrix4.copy(m)]);
        entry.renderedSignature = staticSignature;
        entry.casterFaces = faces;
        entry.casterChannelMask = channelMask;
        entry.hasContent = true;
        refreshes.add(entry);
      }
      return entry;
    }

    final spotEntries = <LocalShadowCacheEntry?>[];
    if (spots != null) {
      for (var s = 0; s < spots.casters.length; s++) {
        final light = spots.casters[s].light;
        spotEntries.add(
          use(
            spots.casters[s],
            enabled: light.cacheStaticShadows,
            matrices: [spots.matrices[s]],
            tileCount: 1,
            tileSize: spotTileSizes[s],
            faces: light.shadowCasterFaces,
            channelMask: spots.casterChannelMasks[s],
          ),
        );
      }
    }
    final pointEntries = <LocalShadowCacheEntry?>[];
    if (points != null) {
      for (var s = 0; s < points.casters.length; s++) {
        final light = points.casters[s].light;
        pointEntries.add(
          use(
            points.casters[s],
            enabled: light.cacheStaticShadows,
            matrices: [
              for (var f = 0; f < kPointShadowFaces; f++)
                points.faceMatrix(s, f),
            ],
            tileCount: kPointShadowTilesPerLight,
            tileSize: pointTileSizes[s],
            faces: light.shadowCasterFaces,
            channelMask: points.casterChannelMasks[s],
          ),
        );
      }
    }
    _entries.removeWhere((_, entry) {
      if (_frame - entry.lastUsedFrame <= keepFrames) return false;
      _release(entry);
      return true;
    });
    return LocalShadowCachePlan(
      spots: spotEntries,
      points: pointEntries,
      refreshes: refreshes,
      cache: this,
    );
  }

  /// Releases every cached tile.
  void clear() {
    _entries.clear();
    _spareTiles.clear();
    _depths.clear();
  }

  static bool _sameMatrices(List<Matrix4> a, List<Matrix4> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i].storage;
      final y = b[i].storage;
      for (var j = 0; j < 16; j++) {
        if (x[j] != y[j]) return false;
      }
    }
    return true;
  }
}

/// Where face [face] of a point light's cube sits within its atlas tiles:
/// the tile index (0 or 1) and the quadrant's offset and edge inside that
/// tile, for a tile of edge [tileSize]. Must stay in lockstep with the
/// shader's face -> atlas mapping (SamplePointShadow).
({int tile, int x, int y, int size}) pointFaceQuadrant(int face, int tileSize) {
  final half = tileSize ~/ 2;
  final q = face % 4;
  return (tile: face ~/ 4, x: (q & 1) * half, y: (q >> 1) * half, size: half);
}

/// The atlas tile edges of a frame's spot slots in [layout].
List<int> spotTileSizes(ShadowAtlasLayout layout, int count) => [
  for (var s = 0; s < count; s++) layout.spotTiles[s].size,
];

/// The atlas tile edges of a frame's point slots in [layout] (both of a
/// light's tiles share an edge).
List<int> pointTileSizes(ShadowAtlasLayout layout, int count) => [
  for (var s = 0; s < count; s++)
    layout.pointTiles[s * kPointShadowTilesPerLight].size,
];
