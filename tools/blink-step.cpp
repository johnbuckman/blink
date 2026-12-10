// blink-step: reads a STEP file with OpenCASCADE and writes its surfaces as a binary STL,
// in millimetres. Blink runs it as a helper (Contents/Helpers) so a crash on a bad file
// can't take the viewer down, and caches the STL.
//
//   blink-step in.step out.stl
//
// Prints "BLINK-OK <triangles>" on success. Exit status 1 on failure.

#include <STEPControl_Reader.hxx>
#include <IFSelect_ReturnStatus.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRepBndLib.hxx>
#include <Bnd_Box.hxx>
#include <BRep_Tool.hxx>
#include <Poly_Triangulation.hxx>
#include <TopExp_Explorer.hxx>
#include <TopoDS.hxx>
#include <TopoDS_Face.hxx>
#include <TopLoc_Location.hxx>
#include <Message.hxx>
#include <Message_Messenger.hxx>
#include <gp_Pnt.hxx>
#include <gp_Trsf.hxx>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

int main(int argc, char** argv) {
    if (argc != 3) {
        std::fprintf(stderr, "usage: blink-step in.step out.stl\n");
        return 2;
    }
    // OCCT reports progress and warnings on stdout; keep it quiet.
    Message::DefaultMessenger()->RemovePrinters(STANDARD_TYPE(Message_Printer));

    STEPControl_Reader reader;
    if (reader.ReadFile(argv[1]) != IFSelect_RetDone) {
        std::fprintf(stderr, "blink-step: not a STEP file OpenCASCADE can read\n");
        return 1;
    }
    reader.TransferRoots();
    TopoDS_Shape shape = reader.OneShape();
    if (shape.IsNull()) {
        std::fprintf(stderr, "blink-step: no shapes in the file\n");
        return 1;
    }

    // Fineness relative to the model's size, as the FreeCAD route used.
    Bnd_Box box;
    BRepBndLib::Add(shape, box);
    double diag = box.IsVoid() ? 1.0 : std::sqrt(box.SquareExtent());
    if (diag <= 0) diag = 1.0;
    BRepMesh_IncrementalMesh mesh(shape, diag * 0.0003, Standard_False, 0.1, Standard_True);

    std::vector<float> tris;   // 9 floats per triangle
    for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Face& face = TopoDS::Face(ex.Current());
        TopLoc_Location loc;
        Handle(Poly_Triangulation) t = BRep_Tool::Triangulation(face, loc);
        if (t.IsNull()) continue;
        const gp_Trsf trsf = loc.Transformation();
        const bool reversed = face.Orientation() == TopAbs_REVERSED;
        for (int i = 1; i <= t->NbTriangles(); i++) {
            int a, b, c;
            t->Triangle(i).Get(a, b, c);
            if (reversed) std::swap(b, c);
            for (int k : {a, b, c}) {
                gp_Pnt p = t->Node(k).Transformed(trsf);
                tris.push_back(float(p.X()));
                tris.push_back(float(p.Y()));
                tris.push_back(float(p.Z()));
            }
        }
    }
    const uint32_t count = uint32_t(tris.size() / 9);
    if (count == 0) {
        std::fprintf(stderr, "blink-step: no surfaces to draw\n");
        return 1;
    }

    FILE* f = std::fopen(argv[2], "wb");
    if (!f) {
        std::fprintf(stderr, "blink-step: can't write %s\n", argv[2]);
        return 1;
    }
    char header[80] = {0};
    std::snprintf(header, sizeof header, "blink-step (OpenCASCADE)");
    std::fwrite(header, 1, 80, f);
    std::fwrite(&count, 4, 1, f);
    const uint16_t attr = 0;
    for (uint32_t i = 0; i < count; i++) {
        const float* v = &tris[size_t(i) * 9];
        float n[3] = {0, 0, 0};    // Blink works out normals itself
        std::fwrite(n, 4, 3, f);
        std::fwrite(v, 4, 9, f);
        std::fwrite(&attr, 2, 1, f);
    }
    std::fclose(f);
    std::printf("BLINK-OK %u\n", count);
    return 0;
}
