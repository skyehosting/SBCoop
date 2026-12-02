#include "pose_space.hpp"

#include <cmath>

namespace sbcoop
{
    namespace
    {
        constexpr float kSmallNumber = 1.e-8f;          // SMALL_NUMBER, GetSafeScaleReciprocal's tolerance
        constexpr float kKindaSmallNumber = 1.e-4f;     // KINDA_SMALL_NUMBER, FQuat(FMatrix)'s zero-axis test
        constexpr float kThreshQuatNormalized = 0.01f;  // THRESH_QUAT_NORMALIZED, FTransform::IsRotationNormalized

        // a * b (Hamilton product, UE's FQuat operator* / VectorQuaternionMultiply2: b applies first, then a)
        void quat_multiply(const float a[4], const float b[4], float out[4])
        {
            const float x = a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1];
            const float y = a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0];
            const float z = a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3];
            const float w = a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2];
            out[0] = x;
            out[1] = y;
            out[2] = z;
            out[3] = w;
        }

        // q rotates v (VectorQuaternionRotateVector): t = 2 (q.xyz x v); v' = v + q.w t + q.xyz x t
        void rotate_vector(const float q[4], const float v[3], float out[3])
        {
            const float tx = 2.f * (q[1] * v[2] - q[2] * v[1]);
            const float ty = 2.f * (q[2] * v[0] - q[0] * v[2]);
            const float tz = 2.f * (q[0] * v[1] - q[1] * v[0]);
            out[0] = v[0] + q[3] * tx + (q[1] * tz - q[2] * ty);
            out[1] = v[1] + q[3] * ty + (q[2] * tx - q[0] * tz);
            out[2] = v[2] + q[3] * tz + (q[0] * ty - q[1] * tx);
        }

        float safe_reciprocal(float s) { return std::fabs(s) <= kSmallNumber ? 0.f : 1.f / s; }

        bool negative(const float s[3]) { return s[0] < 0.f || s[1] < 0.f || s[2] < 0.f; }

        bool normalized(const float q[4])
        {
            const float size = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
            return std::fabs(1.f - size) <= kThreshQuatNormalized;
        }

        bool finite(const Xform& x)
        {
            for (float v : x.q)
                if (!std::isfinite(v)) return false;
            for (float v : x.t)
                if (!std::isfinite(v)) return false;
            for (float v : x.s)
                if (!std::isfinite(v)) return false;
            return true;
        }

        // ---- the engine's mirrored path (a negative scale) -----------------------------------------------------------
        // A 4x4 matrix in FMatrix's layout: row vectors (v' = v M), rows 0-2 the scaled axes, row 3 the translation.
        struct Matrix
        {
            double m[4][4];
        };

        // FTransform::ToMatrixWithScale
        Matrix to_matrix_with_scale(const Xform& x)
        {
            const double qx = x.q[0], qy = x.q[1], qz = x.q[2], qw = x.q[3];
            const double x2 = qx + qx, y2 = qy + qy, z2 = qz + qz;
            const double xx2 = qx * x2, yy2 = qy * y2, zz2 = qz * z2;
            const double yz2 = qy * z2, wx2 = qw * x2;
            const double xy2 = qx * y2, wz2 = qw * z2;
            const double xz2 = qx * z2, wy2 = qw * y2;
            Matrix out{};
            out.m[0][0] = (1.0 - (yy2 + zz2)) * x.s[0];
            out.m[0][1] = (xy2 + wz2) * x.s[0];
            out.m[0][2] = (xz2 - wy2) * x.s[0];
            out.m[1][0] = (xy2 - wz2) * x.s[1];
            out.m[1][1] = (1.0 - (xx2 + zz2)) * x.s[1];
            out.m[1][2] = (yz2 + wx2) * x.s[1];
            out.m[2][0] = (xz2 + wy2) * x.s[2];
            out.m[2][1] = (yz2 - wx2) * x.s[2];
            out.m[2][2] = (1.0 - (xx2 + yy2)) * x.s[2];
            out.m[3][0] = x.t[0];
            out.m[3][1] = x.t[1];
            out.m[3][2] = x.t[2];
            out.m[3][3] = 1.0;
            return out;
        }

        // a * b: a applies first (FMatrix::operator*)
        Matrix multiply(const Matrix& a, const Matrix& b)
        {
            Matrix r{};
            for (int i = 0; i < 4; ++i)
                for (int j = 0; j < 4; ++j)
                {
                    double sum = 0.0;
                    for (int k = 0; k < 4; ++k) sum += a.m[i][k] * b.m[k][j];
                    r.m[i][j] = sum;
                }
            return r;
        }

        bool axis_nearly_zero(const Matrix& m, int row, double tolerance)
        {
            return std::fabs(m.m[row][0]) <= tolerance && std::fabs(m.m[row][1]) <= tolerance &&
                   std::fabs(m.m[row][2]) <= tolerance;
        }

        // FMatrix::Inverse of a transform's matrix (its last column 0 0 0 1): every axis nearly zero gives zeros with
        // M[3][3] = 1, a zero determinant the identity, else the inverse (of the 3x3 part, and the translation undone).
        Matrix inverse(const Matrix& a)
        {
            Matrix r{};
            if (axis_nearly_zero(a, 0, kSmallNumber) && axis_nearly_zero(a, 1, kSmallNumber) &&
                axis_nearly_zero(a, 2, kSmallNumber))
            {
                r.m[3][3] = 1.0;
                return r;
            }
            const auto& m = a.m;
            const double c00 = m[1][1] * m[2][2] - m[1][2] * m[2][1];
            const double c01 = m[1][2] * m[2][0] - m[1][0] * m[2][2];
            const double c02 = m[1][0] * m[2][1] - m[1][1] * m[2][0];
            const double det = m[0][0] * c00 + m[0][1] * c01 + m[0][2] * c02;
            if (det == 0.0)
            {
                for (int i = 0; i < 4; ++i) r.m[i][i] = 1.0;
                return r;
            }
            const double inv = 1.0 / det;
            r.m[0][0] = c00 * inv;
            r.m[1][0] = c01 * inv;
            r.m[2][0] = c02 * inv;
            r.m[0][1] = (m[0][2] * m[2][1] - m[0][1] * m[2][2]) * inv;
            r.m[1][1] = (m[0][0] * m[2][2] - m[0][2] * m[2][0]) * inv;
            r.m[2][1] = (m[0][1] * m[2][0] - m[0][0] * m[2][1]) * inv;
            r.m[0][2] = (m[0][1] * m[1][2] - m[0][2] * m[1][1]) * inv;
            r.m[1][2] = (m[0][2] * m[1][0] - m[0][0] * m[1][2]) * inv;
            r.m[2][2] = (m[0][0] * m[1][1] - m[0][1] * m[1][0]) * inv;
            for (int j = 0; j < 3; ++j)
                r.m[3][j] = -(m[3][0] * r.m[0][j] + m[3][1] * r.m[1][j] + m[3][2] * r.m[2][j]);
            r.m[3][3] = 1.0;
            return r;
        }

        // FMatrix::RemoveScaling(SMALL_NUMBER): each axis made unit length, an axis of (nearly) zero length kept
        void remove_scaling(Matrix& m)
        {
            for (int row = 0; row < 3; ++row)
            {
                const double sum = m.m[row][0] * m.m[row][0] + m.m[row][1] * m.m[row][1] + m.m[row][2] * m.m[row][2];
                const double scale = sum - kSmallNumber >= 0.0 ? 1.0 / std::sqrt(sum) : 1.0;
                for (int k = 0; k < 3; ++k) m.m[row][k] *= scale;
            }
        }

        // FQuat(const FMatrix&): the identity when an axis is nearly zero, else from the trace
        void quat_from_matrix(const Matrix& m, float q[4])
        {
            if (axis_nearly_zero(m, 0, kKindaSmallNumber) || axis_nearly_zero(m, 1, kKindaSmallNumber) ||
                axis_nearly_zero(m, 2, kKindaSmallNumber))
            {
                q[0] = q[1] = q[2] = 0.f;
                q[3] = 1.f;
                return;
            }
            const double tr = m.m[0][0] + m.m[1][1] + m.m[2][2];
            double out[4];
            if (tr > 0.0)
            {
                const double inv_s = 1.0 / std::sqrt(tr + 1.0);
                out[3] = 0.5 * (1.0 / inv_s);
                const double s = 0.5 * inv_s;
                out[0] = (m.m[1][2] - m.m[2][1]) * s;
                out[1] = (m.m[2][0] - m.m[0][2]) * s;
                out[2] = (m.m[0][1] - m.m[1][0]) * s;
            }
            else
            {
                int i = 0;
                if (m.m[1][1] > m.m[0][0]) i = 1;
                if (m.m[2][2] > m.m[i][i]) i = 2;
                static const int next[3] = {1, 2, 0};
                const int j = next[i];
                const int k = next[j];
                double s = m.m[i][i] - m.m[j][j] - m.m[k][k] + 1.0;
                const double inv_s = 1.0 / std::sqrt(s); // a negative s gives NaN, as the engine's: refused by the caller
                out[i] = 0.5 * (1.0 / inv_s);
                s = 0.5 * inv_s;
                out[3] = (m.m[j][k] - m.m[k][j]) * s;
                out[j] = (m.m[i][j] + m.m[j][i]) * s;
                out[k] = (m.m[i][k] + m.m[k][i]) * s;
            }
            for (int n = 0; n < 4; ++n) q[n] = static_cast<float>(out[n]);
        }

        // FQuat::Normalize(SMALL_NUMBER)
        void normalize_quat(float q[4])
        {
            const double sum = double(q[0]) * q[0] + double(q[1]) * q[1] + double(q[2]) * q[2] + double(q[3]) * q[3];
            if (sum >= kSmallNumber)
            {
                const double scale = 1.0 / std::sqrt(sum);
                for (int n = 0; n < 4; ++n) q[n] = static_cast<float>(q[n] * scale);
            }
            else
            {
                q[0] = q[1] = q[2] = 0.f;
                q[3] = 1.f;
            }
        }

        // FTransform::GetRelativeTransformUsingMatrixWithScale, through ConstructTransformFromMatrixWithDesiredScale
        bool relative_by_matrix(const Xform& child, const Xform& parent, Xform& out)
        {
            Matrix m = multiply(to_matrix_with_scale(child), inverse(to_matrix_with_scale(parent)));
            float desired[3];
            for (int k = 0; k < 3; ++k) desired[k] = child.s[k] * safe_reciprocal(parent.s[k]);
            remove_scaling(m);
            for (int row = 0; row < 3; ++row)
            {
                const double sign = desired[row] >= 0.f ? 1.0 : -1.0; // VectorSign: 1 for zero
                for (int k = 0; k < 3; ++k) m.m[row][k] *= sign;
            }
            quat_from_matrix(m, out.q);
            // a NaN from a bad read (or the engine's own negative-trace case) must not become the identity in Normalize
            for (float v : out.q)
                if (!std::isfinite(v)) return false;
            normalize_quat(out.q);
            for (int k = 0; k < 3; ++k)
            {
                out.s[k] = desired[k];
                out.t[k] = static_cast<float>(m.m[3][k]);
            }
            return true;
        }
    } // namespace

    bool relative_transform(const Xform& child, const Xform& parent, Xform& out)
    {
        // the engine would give the identity here: that is no pose the game drew, so nothing is sent (a bad read)
        if (!normalized(parent.q)) return false;
        Xform r{};
        if (negative(child.s) || negative(parent.s))
        {
            if (!relative_by_matrix(child, parent, r)) return false;
        }
        else
        {
            const float recip[3] = {safe_reciprocal(parent.s[0]), safe_reciprocal(parent.s[1]), safe_reciprocal(parent.s[2])};
            const float inverse_q[4] = {-parent.q[0], -parent.q[1], -parent.q[2], parent.q[3]}; // a unit quaternion's inverse
            for (int k = 0; k < 3; ++k) r.s[k] = child.s[k] * recip[k];
            const float d[3] = {child.t[0] - parent.t[0], child.t[1] - parent.t[1], child.t[2] - parent.t[2]};
            float rotated[3];
            rotate_vector(inverse_q, d, rotated);
            for (int k = 0; k < 3; ++k) r.t[k] = rotated[k] * recip[k];
            quat_multiply(inverse_q, child.q, r.q);
        }
        if (!finite(r)) return false;
        out = r;
        return true;
    }

    bool local_from_component(const std::vector<Xform>& cs, const std::vector<int>& parents, std::vector<Xform>& local,
                              int* bad, TurnRefusal* why)
    {
        auto refuse = [&](int bone, TurnRefusal reason) {
            if (bad) *bad = bone;
            if (why) *why = reason;
            return false;
        };
        const size_t n = cs.size();
        if (parents.size() != n || n == 0) return refuse(-1, TurnRefusal::BadParent);
        local.resize(n);
        for (size_t i = 0; i < n; ++i)
        {
            const int p = parents[i];
            if (p < -1 || p >= static_cast<int>(n) || p == static_cast<int>(i)) return refuse(static_cast<int>(i), TurnRefusal::BadParent);
            if (p == -1)
            {
                local[i] = cs[i]; // a root: its parent space is the component's
                continue;
            }
            if (!normalized(cs[size_t(p)].q)) return refuse(static_cast<int>(i), TurnRefusal::ParentNotNormalized);
            if (!relative_transform(cs[i], cs[size_t(p)], local[i])) return refuse(static_cast<int>(i), TurnRefusal::NotFinite);
        }
        if (bad) *bad = -1;
        if (why) *why = TurnRefusal::None;
        return true;
    }
} // namespace sbcoop
