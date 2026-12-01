"""Perspective calibration and optional screen detection for the bench viewer."""
import math


def screen_point(corners, point):
    """Invert the projective transform from the unit square to a clockwise quad."""
    def pair(value):
        if (not isinstance(value, list) or len(value) != 2 or
                any(type(n) not in (int, float) or not 0 <= n <= 1 for n in value)):
            raise ValueError("Expected normalized camera coordinates.")
        return value

    if not isinstance(corners, list) or len(corners) != 4:
        raise ValueError("Select four screen corners.")
    quad = [pair(p) for p in corners]
    x, y = pair(point)
    for i in range(4):
        a, b, c = quad[i-2], quad[i-1], quad[i]
        if (b[0]-a[0])*(c[1]-b[1]) - (b[1]-a[1])*(c[0]-b[0]) < 1e-6:
            raise ValueError("Select four distinct corners clockwise from top left.")
    (x0,y0), (x1,y1), (x2,y2), (x3,y3) = quad
    dx1, dx2, dx3 = x1-x2, x3-x2, x0-x1+x2-x3
    dy1, dy2, dy3 = y1-y2, y3-y2, y0-y1+y2-y3
    det = dx1*dy2 - dx2*dy1
    g = (dx3*dy2 - dx2*dy3) / det
    h = (dx1*dy3 - dx3*dy1) / det
    a, b = x1-x0 + g*(x1-x), x3-x0 + h*(x3-x)
    c, d = y1-y0 + g*(y1-y), y3-y0 + h*(y3-y)
    det = a*d - b*c
    if abs(det) < 1e-12:
        raise ValueError("Outside the calibrated screen.")
    u = ((x-x0)*d - b*(y-y0)) / det
    v = (a*(y-y0) - (x-x0)*c) / det
    if not all(-1e-9 <= n <= 1+1e-9 for n in (u, v)):
        raise ValueError("Outside the calibrated screen.")
    return [min(1, max(0, n)) for n in (u, v)]


def detect_screen(jpeg):
    import cv2
    import numpy as np

    gray = cv2.imdecode(np.frombuffer(jpeg, np.uint8), cv2.IMREAD_GRAYSCALE)
    if gray is None:
        raise ValueError("Cannot decode camera frame.")
    height, width = gray.shape
    edges = cv2.Canny(cv2.GaussianBlur(gray, (5, 5), 0), 35, 100)
    edges = cv2.morphologyEx(edges, cv2.MORPH_CLOSE, np.ones((5, 5), np.uint8))
    contours, _ = cv2.findContours(edges, cv2.RETR_LIST, cv2.CHAIN_APPROX_SIMPLE)
    candidate = None
    for contour in sorted(contours, key=cv2.contourArea, reverse=True):
        if cv2.contourArea(contour) < height * width * .04:
            break
        quad = cv2.approxPolyDP(contour, .02 * cv2.arcLength(contour, True), True)
        if len(quad) != 4 or not cv2.isContourConvex(quad):
            continue
        pixels = quad.reshape(4, 2)
        if any(min(x/width, y/height, 1-x/width, 1-y/height) < .005 for x, y in pixels):
            continue
        if candidate is None:
            candidate = quad
            continue
        # A similarly sized contour inside the bezel often follows the active glass.
        ratio = cv2.contourArea(quad) / cv2.contourArea(candidate)
        if .55 <= ratio <= .94 and all(cv2.pointPolygonTest(candidate, (float(x), float(y)), False) > 0
                                       for x, y in pixels):
            candidate = quad
            break
    if candidate is not None:
        points = [(float(x)/width, float(y)/height) for x, y in candidate.reshape(4, 2)]
        cx, cy = np.mean(points, axis=0)
        points.sort(key=lambda p: math.atan2(p[1]-cy, p[0]-cx))
        first = min(range(4), key=lambda i: sum(points[i]))
        return points[first:] + points[:first]
    raise ValueError("No screen rectangle found. Select the corners manually.")
