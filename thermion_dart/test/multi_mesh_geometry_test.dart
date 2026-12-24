import 'dart:convert';
import 'dart:math';

import 'package:test/test.dart';
import 'package:thermion_dart/thermion_dart.dart';
import 'package:thermion_dart/src/filament/src/implementation/ffi_asset.dart';

import 'helpers.dart';

/// Mesh of each node below, keyed by the node's x translation (no names).
const Map<int, List<int>> _vertexCountsByX = {
  -3: [3], // triangle
  -1: [4, 5], // two primitives: quad + pentagon
  1: [6], // hexagon
  3: [6], // the same hexagon mesh again
};

/// A GLB of unnamed, unlit mesh nodes: two roots, nested children, a node
/// order that is not the depth-first order, one mesh with two primitives and
/// one mesh shared by two nodes.
Uint8List _multiMeshGlb() {
  final bin = BytesBuilder();
  final accessors = <Map<String, Object>>[];
  final views = <Map<String, Object>>[];

  int accessor(TypedData data, int componentType, String type, int count, [Map<String, Object> extra = const {}]) {
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    views.add({'buffer': 0, 'byteOffset': bin.length, 'byteLength': bytes.length});
    bin.add(bytes);
    bin.add(List.filled((4 - bytes.length % 4) % 4, 0));
    accessors.add({
      'bufferView': views.length - 1,
      'componentType': componentType,
      'count': count,
      'type': type,
      ...extra,
    });
    return accessors.length - 1;
  }

  // A regular polygon fan of [sides] corners, centred [dy] above the origin.
  Map<String, Object> polygon(int sides, double radius, double dy) {
    final positions = Float32List(sides * 3);
    for (var i = 0; i < sides; i++) {
      final angle = 2 * pi * i / sides;
      positions[i * 3] = radius * cos(angle);
      positions[i * 3 + 1] = dy + radius * sin(angle);
    }
    final indices = Uint16List.fromList([
      for (var i = 1; i < sides - 1; i++) ...[0, i, i + 1],
    ]);
    return {
      'attributes': {
        'POSITION': accessor(positions, 5126, 'VEC3', sides, {
          'min': [-radius, dy - radius, 0],
          'max': [radius, dy + radius, 0],
        }),
      },
      'indices': accessor(indices, 5123, 'SCALAR', indices.length),
      'material': 0,
    };
  }

  final meshes = [
    {
      'primitives': [polygon(3, 0.9, 0)],
    },
    {
      'primitives': [polygon(4, 0.8, 1), polygon(5, 0.5, -1)],
    },
    {
      'primitives': [polygon(6, 0.7, 0)],
    },
  ];
  final json = utf8.encode(
    jsonEncode({
      'asset': {'version': '2.0'},
      'extensionsUsed': ['KHR_materials_unlit'],
      'materials': [
        {
          'doubleSided': true,
          'pbrMetallicRoughness': {
            'baseColorFactor': [1, 1, 1, 1],
          },
          'extensions': {'KHR_materials_unlit': <String, Object>{}},
        },
      ],
      'scene': 0,
      'scenes': [
        {
          'nodes': [4, 2],
        },
      ],
      'nodes': [
        {
          'mesh': 2,
          'translation': [1, 0, 0],
        },
        {
          'mesh': 1,
          'translation': [-1, 0, 0],
        },
        {
          'mesh': 2,
          'translation': [3, 0, 0],
        },
        // Carries no mesh; sits between the root and two of its meshes.
        {
          'children': [1, 0],
        },
        {
          'mesh': 0,
          'translation': [-3, 0, 0],
          'children': [5],
        },
        // Undoes the parent's translation for its own children.
        {
          'translation': [3, 0, 0],
          'children': [3],
        },
      ],
      'meshes': meshes,
      'accessors': accessors,
      'bufferViews': views,
      'buffers': [
        {'byteLength': bin.length},
      ],
    }),
  );

  final jsonChunk = [...json, ...List.filled((4 - json.length % 4) % 4, 0x20)];
  final binChunk = bin.toBytes();
  final total = 12 + 8 + jsonChunk.length + 8 + binChunk.length;
  Uint8List words(List<int> values) => Uint32List.fromList(values).buffer.asUint8List();
  return (BytesBuilder()
        ..add(words([0x46546C67, 2, total]))
        ..add(words([jsonChunk.length, 0x4E4F534A]))
        ..add(jsonChunk)
        ..add(words([binChunk.length, 0x004E4942]))
        ..add(binChunk))
      .toBytes();
}

void main() async {
  final testHelper = TestHelper("multi_mesh_geometry");
  await testHelper.setup();

  test('every instance keeps its own meshes when geometry buffers are accessible', () async {
    await ViewerBuilder(testHelper, cameraPosition: Vector3(0, 0, 16)).setBackgroundColor(kRed).execute((result) async {
      final viewer = result.viewer;
      final app = FilamentApp.instance!;
      final glb = _multiMeshGlb();

      // Two pre-allocated instances and one created afterwards: the two native
      // paths that hand the rebuilt buffers to an instance.
      Future<(ThermionAsset, List<ThermionAsset>)> load(Set<SceneAssetGeometryCapability> capabilities) async {
        final owner = await viewer.loadGltfFromBuffer(
          glb,
          addToScene: false,
          initialInstances: 2,
          requiredGeometryCapabilities: capabilities,
        );
        final instances = <ThermionAsset>[...await owner.getInstances(), await owner.createInstance()];
        expect(instances.length, 3);
        for (var i = 0; i < instances.length; i++) {
          await viewer.addToScene(instances[i]);
          await instances[i].setTransform(Matrix4.translation(Vector3(0, 3.0 * (i - 1), 0)));
        }
        return (owner, instances);
      }

      Future<Uint8List> pixels(String name) async => (await testHelper.capture(viewer.view, name)).values.single;

      final (plain, plainInstances) = await load(const {});
      final expected = await pixels("plain");
      for (final instance in plainInstances) {
        await viewer.removeFromScene(instance);
      }
      await viewer.destroyAsset(plain);

      final (owner, instances) = await load(const {SceneAssetGeometryCapability.accessibleGeometryBuffers});
      final actual = await pixels("accessible");
      expect(actual, orderedEquals(expected), reason: 'rebuilt geometry must draw like the gltfio geometry');

      for (final instance in instances) {
        final seen = <int>[];
        for (final entity in await instance.getChildEntities()) {
          if (!app.renderableManager.isRenderable(entity)) continue;
          final x = (await app.getLocalTransform(entity)).getTranslation().x.round();
          final offset = await (owner as FFIAsset).getPrimitiveOffsetForEntity(entity);
          expect(offset, greaterThanOrEqualTo(0));
          expect(
            [
              for (var i = 0; i < _vertexCountsByX[x]!.length; i++)
                owner.getVertexBuffer(primitiveIndex: offset + i)!.getVertexCount(),
            ],
            _vertexCountsByX[x],
            reason: 'node at x=$x',
          );
          seen.add(x);
        }
        expect(seen, unorderedEquals(_vertexCountsByX.keys));
      }
    });
  });
}
